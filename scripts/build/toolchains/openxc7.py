"""OpenXC7 backend: board builds with TOOLCHAIN=openxc7 (Yosys, nextpnr-xilinx and Project X-Ray).

Prism depends only on the command lines of Yosys with the yosys-slang plugin,
nextpnr-xilinx, fasm2frames and xc7frames2bit; scripts/openxc7/attempt.py
alone reads nextpnr-xilinx's report.json. The environment names the tools and
device data: YOSYS (default yosys), NEXTPNR_XILINX (default nextpnr-xilinx),
FASM2FRAMES (default fasm2frames), XC7FRAMES2BIT (default xc7frames2bit),
OPENXC7_DB_ROOT (the prjxray-db directory that holds one directory per device
family) and, optionally, OPENXC7_CHIPDB (a nextpnr-xilinx chip database that
replaces the one installed for the board's part). The command lines are those
of the openXC7 distribution's himbaechel-based nextpnr-xilinx.

make synth runs Yosys on the board-top sources into
board/openxc7/post_synth.json and writes utilization.json. route and bitstream
synthesize first, then run attempt.py once per strategy: nextpnr-xilinx places
and routes the netlist with board/openxc7/nextpnr.xdc, and fasm2frames and
xc7frames2bit encode its FASM as routed.bit.

nextpnr.xdc holds the pad assignments, the reference clock and one
create_clock per generated domain on its buffered clock net; nextpnr-xilinx
names each clock after the net it drives. It estimates setup timing for paths
within each clock; the platform's clock
uncertainty is subtracted from that slack. It reports no hold analysis and
leaves paths between different clocks unchecked, so attempts pass on setup
slack alone and bitstream.json records timing_check = "setup-estimate".
Constraints whose timing meaning nextpnr-xilinx cannot apply, such as the SPI
return delays, are rejected before any tool runs.
"""
import json
from pathlib import Path
import re
import shutil
import sys

from scripts.build import implementation
from scripts.build.manifests import write_changed
from scripts.build.system_platform import ControllerClock, constrained_ports, top_ports, xdc_commands
from scripts.build.toolchains import executable_identity, stat_identity
from scripts.build.toolchains import vivado

ROOT = Path(__file__).resolve().parents[3]
STRATEGIES = ROOT / 'scripts/openxc7/strategies.toml'
ATTEMPT = ROOT / 'scripts/openxc7/attempt.py'
SYNTHESIS = 'post_synth.json'
# The module that scripts/build/system.py writes and the board top instantiates.
SYSTEM_TOP = 'prism_system'

# Project X-Ray device families by the part-number prefix of a 7-series device.
FAMILIES = {'xc7a': 'artix7', 'xc7k': 'kintex7', 'xc7s': 'spartan7', 'xc7z': 'zynq7'}
# Board constraints this backend accepts: port pads, configuration-bank
# properties (bitstream DRC settings in Vivado, absent from the FASM), one
# primary clock, false paths and the global clock uncertainty.
IOSTANDARDS = {'LVCMOS12', 'LVCMOS15', 'LVCMOS18', 'LVCMOS25', 'LVCMOS33'}
DESIGN_PROPERTIES = {'CFGBVS', 'CONFIG_VOLTAGE'}
COMMANDS = {'set_property', 'create_clock', 'set_false_path', 'set_clock_uncertainty'}


def family(part):
    """Project X-Ray family directory name of PART, from its part-number prefix."""
    prefix = part.lower()[:4]
    if prefix not in FAMILIES:
        raise ValueError(f'TOOLCHAIN=openxc7 builds 7-series parts ({", ".join(sorted(FAMILIES))}...); '
                         f'the platform part is {part}')
    return FAMILIES[prefix]


def _properties(words):
    """(name, value) pairs of a set_property command, or None for a malformed one."""
    if len(words) == 4 and words[1] == '-dict':
        pairs = words[2].strip('{}').split()
        return list(zip(pairs[::2], pairs[1::2])) if len(pairs) % 2 == 0 else None
    if len(words) == 4:
        return [(words[1], words[2])]
    return None


def lint_xdc(lines, input_port):
    """Return one message per command of XDC LINES that this backend cannot apply."""
    errors = []
    clocks = 0
    for number, words in xdc_commands(lines):
        command = words[0]
        reasons = []
        if command not in COMMANDS:
            reasons.append(f'{command} has no nextpnr-xilinx equivalent')
        elif command == 'set_property':
            properties = _properties(words)
            if properties is None:
                reasons.append('set_property takes one property or -dict {NAME VALUE ...} and one target')
            for name, value in properties or []:
                ports = words[-1].startswith('[get_ports ')
                if not ((name == 'PACKAGE_PIN' and ports) or (name == 'IOSTANDARD' and ports and value in IOSTANDARDS)
                        or (name in DESIGN_PROPERTIES and words[-1] == '[current_design]')):
                    reasons.append(f'property {name} {value} is unsupported')
        elif command == 'create_clock':
            clocks += 1
            if clocks > 1:
                reasons.append('a second primary create_clock is unsupported')
            if words[-1] not in (f'[get_ports {input_port}]', f'[get_ports {{{input_port}}}]'):
                reasons.append(f'the primary clock must be on [get_ports {input_port}]')
            if '-period' not in words[:-1] or not re.fullmatch(r'[0-9]+(?:\.[0-9]+)?',
                                                              words[words.index('-period') + 1]):
                reasons.append('create_clock needs a numeric -period')
        elif command == 'set_false_path':
            if '-through' in words:
                reasons.append('-through is unsupported')
        elif command == 'set_clock_uncertainty':
            if words[-1] != '[get_clocks *]':
                reasons.append('clock uncertainty must apply to [get_clocks *]')
        errors += [f'line {number}: {reason}: {" ".join(words)}' for reason in reasons]
    return errors


def nextpnr_xdc(design):
    """Text of the constraints nextpnr-xilinx reads for DESIGN.

    It keeps the pad and primary clock commands of the board XDC and adds one
    create_clock per generated domain on the BUFG output net that board_design
    names domain_<name>_clk, with the period vco_hz / divider gives.
    nextpnr-xilinx would derive the same periods from the clock manager; the
    explicit constraint keeps them equal to the declared ones.
    """
    lines = ['# Generated for nextpnr-xilinx from the board constraints; see scripts/build/toolchains/openxc7.py.']
    for _, words in xdc_commands(design.xdc_lines):
        if words[0] == 'create_clock':
            lines.append(' '.join(words))
        elif words[0] == 'set_property' and words[-1].startswith('[get_ports '):
            pairs = ' '.join(f'{name} {value}' for name, value in _properties(words))
            lines.append(f'set_property -dict {{{pairs}}} {words[-1]}')
    for name, divider in design.bindings.items():
        if isinstance(divider, int):
            period = 1e9 * divider / design.clock['vco_hz']
            lines.append(f'create_clock -period {period:.6f} [get_nets domain_{name}_clk]')
    return '\n'.join(lines) + '\n'


def synthesis_script(design, options):
    """Yosys script that synthesizes the board top into post_synth.json and writes stat.json beside it.

    read_slang elaborates the SoC sources under SYSTEM_TOP; it accepts
    declarations after use, as Vivado and Verilator do. Yosys's own Verilog
    frontend reads the board top, because read_slang cannot pass the clock
    manager's real-valued parameters to a Xilinx cell. The cell library is
    read first, as blackboxes, for both frontends.
    """
    def word(path):
        text = str(path)
        if not text or any(character.isspace() or character == '"' for character in text):
            raise ValueError(f'Path cannot be a Yosys script argument: {text!r}')
        return text

    # sources end with the board top; check() rejects adapter sources.
    *system, top = design.sources
    includes = [f'-I {word(directory)}' for directory in design.layout.include_dirs]
    return '\n'.join([
        '# Generated by scripts/build/toolchains/openxc7.py.',
        'read_verilog -lib +/xilinx/cells_xtra.v',
        ' '.join(['read_slang -D SYNTHESIS', *includes, '--allow-use-before-declare', f'--top {SYSTEM_TOP}',
                  *map(word, system)]),
        ' '.join(['read_verilog -sv -D SYNTHESIS', *includes, word(top)]),
        ' '.join(['synth_xilinx -flatten -abc9 -arch xc7', f'-top {design.top}', *options]),
        'tee -q -o stat.json stat -json',
        f'write_json {SYNTHESIS}']) + '\n'


# Yosys cell types counted in utilization.json.
CELL_GROUPS = {'luts': re.compile(r'LUT[1-6](_2)?$'), 'ffs': re.compile(r'FD[CPRS]E(_1)?$|LD[CP]E$'),
               'carry4': re.compile(r'CARRY4$'), 'muxf7': re.compile(r'MUXF7$'), 'muxf8': re.compile(r'MUXF8$'),
               'ramb36': re.compile(r'RAMB36E1$'), 'ramb18': re.compile(r'RAMB18E1$'),
               'dsp48': re.compile(r'DSP48E1$')}


def utilization(directory):
    """Write utilization.json from Yosys's stat.json; return the counts."""
    try:
        record = json.loads((directory / 'stat.json').read_text())
        cells = record['design']['num_cells_by_type']
    except (OSError, ValueError, KeyError, TypeError):
        raise RuntimeError(f'Yosys reported no cell counts; see {directory / "run.log"}') from None
    counts = {group: sum(count for cell, count in cells.items() if pattern.match(cell))
              for group, pattern in CELL_GROUPS.items()}
    (directory / 'utilization.json').write_text(json.dumps({**counts, 'cells': cells}, indent=2) + '\n')
    print('Yosys synthesis: ' + ', '.join(f'{name} {value}' for name, value in counts.items()), flush=True)
    return counts


def _found(command):
    """The executable COMMAND names on PATH or as a file, or None."""
    return shutil.which(command) or (command if Path(command).is_file() else None)


class OpenXC7:
    """TOOLCHAIN=openxc7: Yosys synthesis and nextpnr-xilinx attempts under board/openxc7/."""
    name = 'openxc7'
    label = 'OpenXC7'
    criterion = 'setup'
    timing_check = 'setup-estimate'
    strategies_path = STRATEGIES
    routed_artifact = 'routed.bit'
    synthesis_checkpoint = SYNTHESIS
    reports = ('report.json', 'summary.txt', 'timing.json')

    def __init__(self, *, output, threads, run, environ):
        self.output, self.threads, self.run = output, threads, run
        self.yosys = environ.get('YOSYS', 'yosys')
        self.nextpnr = environ.get('NEXTPNR_XILINX', 'nextpnr-xilinx')
        self.fasm2frames = environ.get('FASM2FRAMES', 'fasm2frames')
        self.frames2bit = environ.get('XC7FRAMES2BIT', 'xc7frames2bit')
        self.chipdb = environ.get('OPENXC7_CHIPDB')
        self.db_root = environ.get('OPENXC7_DB_ROOT')
        self._identity = None
        self.design = self.directory = self.files = self.stage = self.key = None
        self.options = []

    def device(self):
        """(family database directory, part name) for the design's part."""
        part = self.design.part.lower()
        return Path(self.db_root).expanduser() / family(part), part

    def synthesis_identity(self):
        return {'yosys': executable_identity(self.yosys, '-V')}

    def identity(self):
        if self._identity is None:
            database = part_file = None
            if self.db_root and self.design is not None:
                database, part = self.device()
                part_file = database / part / 'part.yaml'
            self._identity = {**self.synthesis_identity(),
                              'nextpnr_xilinx': executable_identity(self.nextpnr, '--version'),
                              'fasm2frames': stat_identity(_found(self.fasm2frames)) or
                              {'command': self.fasm2frames, 'available': False},
                              'xc7frames2bit': stat_identity(_found(self.frames2bit)) or
                              {'command': self.frames2bit, 'available': False},
                              'chipdb': stat_identity(self.chipdb), 'database': stat_identity(database),
                              'part_file': stat_identity(part_file)}
        return self._identity

    def version(self):
        text = self.identity()['nextpnr_xilinx'].get('version')
        return text.splitlines()[0] if text else 'unavailable'

    def check(self, design):
        family(design.part)
        if design.memory_controller:
            raise ValueError(f'TOOLCHAIN={self.name} cannot build the external RAM controller bound through '
                             f'board.memory ({design.board.memory.controller}); use TOOLCHAIN=vivado')
        adapters = sorted(name for name, resource in design.selected_resources.items() if resource.get('adapter'))
        if adapters:
            raise ValueError(f'TOOLCHAIN={self.name} cannot build a resource with a platform adapter '
                             f'({", ".join(adapters)}, bound through board.adc); use TOOLCHAIN=vivado')
        unknown = sorted(set(design.platform.get('configuration_properties', {})) - DESIGN_PROPERTIES)
        if unknown:
            raise ValueError(f'Platform configuration properties {", ".join(unknown)} are unavailable with '
                             f'TOOLCHAIN={self.name}; it accepts ' + ', '.join(sorted(DESIGN_PROPERTIES)))
        errors = lint_xdc(design.xdc_lines, design.clock['input_port'])
        if errors:
            raise ValueError(f'{design.xdc} has constraints that TOOLCHAIN={self.name} cannot apply; '
                             'use TOOLCHAIN=vivado:\n' + '\n'.join(errors))
        if not any(words[0] == 'create_clock' for _, words in xdc_commands(design.xdc_lines)):
            raise ValueError(f'{design.xdc} needs a create_clock on {design.clock["input_port"]}')
        assigned = constrained_ports(design.xdc_lines, top_ports(design))
        pads = [port if width == 1 else f'{port}[{bit}]'
                for port, width in top_ports(design).items() for bit in range(width)]
        missing = [pad for pad in pads if not {'PACKAGE_PIN', 'IOSTANDARD'} <= assigned.get(pad, {}).keys()]
        if missing:
            raise ValueError('Physical ports without PACKAGE_PIN and IOSTANDARD in the platform constraints: ' +
                             ', '.join(missing))
        if any(isinstance(divider, ControllerClock) for divider in design.bindings.values()):
            raise ValueError(f'TOOLCHAIN={self.name} times only platform-generated clocks')

    def require_device(self):
        """Reject missing device data before an attempt runs."""
        if self.chipdb and not Path(self.chipdb).expanduser().is_file():
            raise ValueError(f'OPENXC7_CHIPDB must name the nextpnr-xilinx chip database of {self.design.part}')
        if not self.db_root or not Path(self.db_root).expanduser().is_dir():
            raise ValueError('OPENXC7_DB_ROOT must name the prjxray-db directory that holds the device families')
        database, part = self.device()
        if not (database / part / 'part.yaml').is_file():
            available = sorted(path.parent.name for path in database.glob('*/part.yaml'))
            raise ValueError(f'OPENXC7_DB_ROOT has no {database.name}/{part}/part.yaml; parts there: ' +
                             (', '.join(available) or 'none'))

    def write(self, design, stage, goal):
        self.design, self.stage = design, stage
        self._identity = None
        self.directory = design.directory / self.name
        self.directory.mkdir(parents=True, exist_ok=True)
        self.options = implementation.synth_options(goal, STRATEGIES)
        script = self.directory / 'synthesize.ys'
        constraints = self.directory / 'nextpnr.xdc'
        write_changed(script, synthesis_script(design, self.options))
        write_changed(constraints, nextpnr_xdc(design))
        self.synthesis_inputs = [*design.inputs, script]
        inputs = [*self.synthesis_inputs, constraints]
        if stage != 'synth':
            self.require_device()
            inputs.append(STRATEGIES)
        manifest = vivado.provenance(design, self.directory, stage, inputs, toolchain=self.name)
        self.files = {'script': script, 'xdc': constraints, 'manifest': manifest, 'directory': self.directory,
                      'synthesis_inputs': self.synthesis_inputs}
        return self.files

    def synthesize(self):
        self.key = implementation.digest(self.synthesis_inputs,
                                         {'tool': self.synthesis_identity(), 'options': self.options})
        command = [self.yosys, '-m', 'slang', '-s', self.files['script']]
        record = implementation.synthesize(self.directory, command, self.key, run=self.run,
                                           checkpoint=self.synthesis_checkpoint)
        if not record['reused']:
            utilization(self.directory)
        return record

    def attempt_command(self, target, strategy_file):
        database, part = self.device()
        chipdb = ['--chipdb', self.chipdb] if self.chipdb else []
        return [sys.executable, '-I', ATTEMPT, '--nextpnr', self.nextpnr, *chipdb, '--xdc', self.files['xdc'],
                '--json', self.directory / SYNTHESIS,
                '--fasm2frames', self.fasm2frames, '--xc7frames2bit', self.frames2bit,
                '--db-root', database, '--part', part, '--uncertainty-ns', self.design.clock['uncertainty_ns'],
                '--threads', self.threads, '--output-dir', target, '--strategy', strategy_file]

    def attempt_inputs(self):
        return [self.directory / SYNTHESIS, self.files['xdc'], ATTEMPT]

    def strategy_names(self, effort):
        return None

    def export(self, attempt, image):
        try:
            shutil.copyfile(Path(attempt['directory']) / self.routed_artifact, image)
            return True
        except OSError:
            image.unlink(missing_ok=True)
            return False

    def timing_advice(self, attempt):
        miss = Path(attempt['directory']) / implementation.MISSED
        return '\n' + miss.read_text().strip() if miss.is_file() else ''
