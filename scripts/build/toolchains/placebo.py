"""Placebo backend: board builds with TOOLCHAIN=placebo (RTL) or TOOLCHAIN=vivado-placebo (Vivado netlist).

Prism depends only on Placebo's command line, its design file (design.toml,
schema_version 1) and literal XDC; scripts/placebo/attempt.py alone reads
its report.json. Placebo's environment: PLACEBO (executable, default
placebo), PLACEBO_GRAPH (compiled device graph; its .nodes index sits beside
it), PLACEBO_DB_ROOT (device database directory), PLACEBO_FRONTEND (yosys or
slang) and PLACEBO_YOSYS (Yosys executable).

TOOLCHAIN=placebo writes board/placebo/design.toml naming the board-top
sources and the literal board XDC. make synth runs placebo synth; route and
bitstream run placebo bitstream, which synthesizes, places, routes, times and
encodes in each attempt. The literal XDC lacks the clock-domain-crossing,
tile/fabric crossing, reset and UART-bridge exceptions that scripts/vivado/
applies after Vivado synthesis, so paths between different board clocks are
timed as synchronous.

TOOLCHAIN=vivado-placebo runs the Vivado board synthesis, with those
exceptions, in board/vivado-placebo/ and exports post_synth.edf and the
resolved post_synth.xdc; placebo bitstream implements that netlist.
"""
import json
import os
from pathlib import Path
import sys

from scripts.build import implementation
from scripts.build.manifests import write_changed
from scripts.build.system_platform import constrained_ports, top_ports, xdc_commands
from scripts.build.toolchains import executable_identity, provenance, stat_identity
from scripts.build.toolchains import vivado

ROOT = Path(__file__).resolve().parents[3]
STRATEGIES = ROOT / 'scripts/placebo/strategies.toml'
ATTEMPT = ROOT / 'scripts/placebo/attempt.py'
FRONTENDS = ('yosys', 'slang')

# The literal XDC subset that placebo bitstream accepts: these commands, these
# set_property values and no -through. Placebo validates the rest itself.
COMMANDS = {'set_property', 'create_clock', 'create_generated_clock', 'set_clock_uncertainty', 'set_input_delay',
            'set_multicycle_path', 'set_max_delay', 'set_false_path', 'set', 'current_instance'}
IOSTANDARDS = {'LVCMOS12', 'LVCMOS15', 'LVCMOS18', 'LVCMOS25', 'LVCMOS33'}
DESIGN_PROPERTIES = {'CFGBVS': 'VCCO', 'CONFIG_VOLTAGE': '3.3'}


def lint_xdc(lines):
    """Return one message per command of XDC LINES outside Placebo's literal subset."""
    errors = []
    clocks = 0
    for number, words in xdc_commands(lines):
        command = words[0]
        reasons = []
        if command not in COMMANDS:
            reasons.append(f'{command} is outside the subset')
        elif '-through' in words:
            reasons.append('-through is unsupported')
        elif command == 'set_property':
            if len(words) == 4 and words[1] == '-dict':
                pairs = words[2].strip('{}').split()
                properties = list(zip(pairs[::2], pairs[1::2])) if len(pairs) % 2 == 0 else [('-dict', words[2])]
            elif len(words) == 4:
                properties = [(words[1], words[2])]
            else:
                properties = [(' '.join(words[1:-1]), '')]
            ports = words[-1].startswith('[get_ports ')
            for name, value in properties:
                if not ((name == 'PACKAGE_PIN' and ports) or (name == 'IOSTANDARD' and ports and value in IOSTANDARDS) or
                        (DESIGN_PROPERTIES.get(name) == value and words[-1] == '[current_design]')):
                    reasons.append(f'property {name} {value} is unsupported'.rstrip())
        elif command == 'create_clock':
            clocks += 1
            if clocks > 1:
                reasons.append('a second primary create_clock is unsupported')
        elif command == 'create_generated_clock':
            reasons += [f'{option} is unsupported' for option in ('-multiply_by', '-edges', '-invert', '-phase')
                        if option in words]
        elif command == 'set_clock_uncertainty':
            if words[-1] != '[get_clocks *]':
                reasons.append('clock uncertainty must apply to [get_clocks *]')
        elif command == 'set_max_delay':
            if '-datapath_only' not in words or '-from' not in words:
                reasons.append('set_max_delay needs -datapath_only and -from')
        elif command == 'set_input_delay':
            if '-add_delay' in words or not {'-max', '-min'} & set(words):
                reasons.append('set_input_delay needs -max or -min, without -add_delay')
        elif command == 'set_multicycle_path':
            if '-start' in words:
                reasons.append('-start is unsupported')
        elif command == 'current_instance':
            if words[1:] != ['-quiet']:
                reasons.append('only current_instance -quiet is supported')
        elif command == 'set':
            if len(words) != 3 or not words[2].startswith('[get_'):
                reasons.append('set only names a [get_ports|get_cells|get_pins ...] selector')
        errors += [f'line {number}: {reason}: {" ".join(words)}' for reason in reasons]
    return errors


def design_toml(directory=None, **fields):
    """Text of a Placebo design file with FIELDS; a None field is left out.

    Placebo resolves relative paths from the design file's directory. A path
    in DIRECTORY, the design file's own directory, is written as its file
    name, so a copied build directory keeps its netlist and constraints; other
    paths are absolute.
    """
    def text(item):
        path = Path(item) if isinstance(item, Path) else None
        if directory is not None and path is not None and path.parent == Path(directory):
            return path.name
        return str(item)

    lines = ['schema_version = 1']
    for key, value in fields.items():
        if value is None:
            continue
        if isinstance(value, (list, tuple)):
            lines.append(f'{key} = [' + ', '.join(json.dumps(text(item)) for item in value) + ']')
        else:
            lines.append(f'{key} = {json.dumps(text(value))}')
    return '\n'.join(lines) + '\n'


def utilization(directory):
    """Write utilization.json from the counts on the last JSON line of placebo synth's run.log; return them."""
    counts = None
    log = directory / 'run.log'
    for line in (log.read_text(errors='replace').splitlines() if log.is_file() else []):
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if isinstance(record, dict) and 'luts' in record:
            counts = record
    if counts is None:
        raise RuntimeError(f'placebo synth reported no resource counts; see {log}')
    names = ('luts', 'ffs', 'carry4', 'muxf7', 'muxf8', 'ramb36', 'dsp48')
    counts = {name: counts.get(name) for name in names}
    (directory / 'utilization.json').write_text(json.dumps(counts, indent=2) + '\n')
    print('Placebo synthesis: ' + ', '.join(f'{name} {value}' for name, value in counts.items()), flush=True)
    return counts


class Placebo:
    """TOOLCHAIN=placebo, or TOOLCHAIN=vivado-placebo with netlist=True; files under board/<name>/."""
    label = 'Placebo'
    criterion = 'all'
    timing_check = 'setup-hold'
    strategies_path = STRATEGIES
    routed_artifact = 'routed.bit'
    bitstream_artifact = 'prism_system.bit'
    reports = ('report.json', 'summary.txt', 'timing.json')

    def __init__(self, *, output, threads, run, environ, netlist=False):
        self.output, self.threads, self.run, self.netlist = output, threads, run, netlist
        self.name = 'vivado-placebo' if netlist else 'placebo'
        self.synthesis_checkpoint = 'post_synth.edf' if netlist else 'post_synth.v'
        self.executable = environ.get('PLACEBO', 'placebo')
        self.graph = environ.get('PLACEBO_GRAPH')
        self.db_root = environ.get('PLACEBO_DB_ROOT')
        self.frontend = environ.get('PLACEBO_FRONTEND') or None
        self.yosys = environ.get('PLACEBO_YOSYS') or None
        self.vivado = vivado.Vivado(output=output, threads=threads, run=run, environ=environ) if netlist else None
        self._identity = None
        self.design = self.directory = self.files = self.stage = self.key = None
        self.options = []

    def frontend_options(self):
        """RTL frontend options; a netlist design rejects them."""
        if self.netlist:
            return []
        return [*(['--frontend', self.frontend] if self.frontend else []),
                *(['--yosys', self.yosys] if self.yosys else [])]

    def synthesis_identity(self):
        """The executables that decide an RTL netlist: Placebo and, with the Yosys frontend, Yosys."""
        identity = {'placebo': executable_identity(self.executable, '--version'), 'frontend': self.frontend}
        if self.frontend != 'slang':
            identity['yosys'] = executable_identity(self.yosys or 'yosys', '-V')
        return identity

    def identity(self):
        if self._identity is None:
            if self.netlist:
                identity = {'placebo': executable_identity(self.executable, '--version'),
                            'vivado': self.vivado.identity()}
            else:
                identity = self.synthesis_identity()
            graph = Path(self.graph).expanduser() if self.graph else None
            identity.update(graph=stat_identity(graph), nodes=stat_identity(graph and graph.with_suffix('.nodes')),
                            db_root=stat_identity(self.db_root))
            self._identity = identity
        return self._identity

    def version(self):
        text = self.identity()['placebo'].get('version')
        return text.splitlines()[0] if text else 'unavailable'

    def check(self, design):
        if self.frontend not in (None, *FRONTENDS):
            raise ValueError('PLACEBO_FRONTEND must be ' + ' or '.join(FRONTENDS))
        if design.memory_controller:
            raise ValueError(f'TOOLCHAIN={self.name} cannot build the external RAM controller bound through '
                             f'board.memory ({design.board.memory.controller}); use TOOLCHAIN=vivado')
        adapters = sorted(name for name, resource in design.selected_resources.items() if resource.get('adapter'))
        if adapters:
            raise ValueError(f'TOOLCHAIN={self.name} cannot build a resource with a platform adapter '
                             f'({", ".join(adapters)}, bound through board.adc); use TOOLCHAIN=vivado')
        for key, value in design.platform.get('configuration_properties', {}).items():
            if DESIGN_PROPERTIES.get(key) != value:
                raise ValueError(f'Platform configuration property {key} = {value!r} is unavailable with '
                                 f'TOOLCHAIN={self.name}; Placebo accepts ' +
                                 ', '.join(f'{name} = {setting!r}' for name, setting in DESIGN_PROPERTIES.items()))
        errors = lint_xdc(design.xdc_lines)
        if errors:
            raise ValueError(f'{design.xdc} has constraints outside the Placebo XDC subset:\n' + '\n'.join(errors))
        assigned = constrained_ports(design.xdc_lines, top_ports(design))
        pads = [port if width == 1 else f'{port}[{bit}]'
                for port, width in top_ports(design).items() for bit in range(width)]
        missing = [pad for pad in pads if not {'PACKAGE_PIN', 'IOSTANDARD'} <= assigned.get(pad, {}).keys()]
        if missing:
            raise ValueError('Physical ports without PACKAGE_PIN and IOSTANDARD in the platform constraints: ' +
                             ', '.join(missing))

    def require_device(self):
        graph = Path(self.graph).expanduser() if self.graph else None
        if graph is None or not graph.is_file() or not graph.with_suffix('.nodes').is_file():
            raise ValueError('PLACEBO_GRAPH must name the compiled device graph, with its .nodes index beside it')
        if not self.db_root or not Path(self.db_root).expanduser().is_dir():
            raise ValueError('PLACEBO_DB_ROOT must name the device database directory')

    def write(self, design, stage, goal):
        self.design, self.stage = design, stage
        self.directory = design.directory / self.name
        self.directory.mkdir(parents=True, exist_ok=True)
        toml = self.directory / 'design.toml'
        # Vivado's own table offers more goals than the Placebo one, so check the goal for both flows.
        self.options = implementation.synth_options(goal, STRATEGIES)
        if self.netlist:
            lines, script_inputs = vivado.synthesis_script(design, goal, exports=[
                'write_edif -force [file join $output post_synth.edf]',
                'write_xdc -force [file join $output post_synth.xdc]'])
            synthesis_tcl = self.directory / 'synthesize.tcl'
            write_changed(synthesis_tcl, vivado.guarded(lines))
            self.synthesis_inputs = [*design.inputs, *script_inputs, synthesis_tcl]
            text = design_toml(self.directory, netlist=self.directory / 'post_synth.edf',
                               constraints=self.directory / 'post_synth.xdc', part=design.part)
        else:
            self.synthesis_inputs = list(design.inputs)
            text = design_toml(sources=design.sources, top=design.top, include_dirs=design.layout.include_dirs,
                               defines=['SYNTHESIS'], part=design.part, constraints=design.xdc)
        write_changed(toml, text)
        inputs = [*self.synthesis_inputs, toml]
        if stage != 'synth':
            self.require_device()
            inputs.append(STRATEGIES)
        manifest = provenance(design, self.directory, stage, inputs, toolchain=self.name)
        self.files = {'design': toml, 'manifest': manifest, 'directory': self.directory,
                      'synthesis_inputs': self.synthesis_inputs}
        return self.files

    def synthesize(self):
        toml = self.files['design']
        if self.netlist:
            # Vivado synthesis with the scripts/vivado/ exceptions, exported for Placebo.
            launcher = self.directory / 'vivado.tcl'
            launcher.write_text(f'set_param general.maxThreads {self.threads}\n'
                                f'source {{{self.directory / "synthesize.tcl"}}}\n')
            self.key = implementation.digest(self.synthesis_inputs, {'tool': self.vivado.identity()})
            record = implementation.synthesize(
                self.directory, [self.vivado.executable, '-mode', 'batch', '-source', launcher, '-log',
                                 self.directory / 'vivado.log', '-journal', self.directory / 'vivado.jou'],
                self.key, run=self.run, checkpoint=self.synthesis_checkpoint)
            constraints = self.directory / 'post_synth.xdc'
            if not constraints.is_file():
                raise RuntimeError(f'Vivado did not write {constraints}; see {self.directory / "run.log"}')
            errors = lint_xdc(constraints.read_text().splitlines())
            if errors:
                raise ValueError(f'{constraints} has constraints outside the Placebo XDC subset:\n' + '\n'.join(errors))
            return record
        self.key = implementation.digest([*self.synthesis_inputs, toml],
                                         {'tool': self.synthesis_identity(), 'options': self.options})
        if self.stage != 'synth':
            # placebo bitstream synthesizes the RTL in each attempt.
            return {'key': self.key, 'checkpoint': None, 'audit_failure': None, 'reused': False}
        command = [self.executable, 'synth', '--design', toml, '--output', self.directory / self.synthesis_checkpoint,
                   *self.frontend_options(), *self.options]
        record = implementation.synthesize(self.directory, command, self.key, run=self.run,
                                           checkpoint=self.synthesis_checkpoint)
        utilization(self.directory)
        return record

    def attempt_command(self, target, strategy_file):
        return [sys.executable, '-I', ATTEMPT, '--placebo', self.executable, '--design', self.files['design'],
                '--graph', self.graph, '--db-root', self.db_root, '--workers', self.threads, '--output-dir', target,
                '--strategy', strategy_file, '--', *self.frontend_options(), *self.options]

    def attempt_inputs(self):
        inputs = [self.files['design'], ATTEMPT]
        if self.netlist:
            inputs += [self.directory / 'post_synth.edf', self.directory / 'post_synth.xdc']
        return inputs

    def strategy_names(self, effort):
        return implementation.table(STRATEGIES)['netlist'] if self.netlist else None

    def export(self, attempt, image):
        return implementation.export_routed(attempt, self.routed_artifact, image)

    def timing_advice(self, attempt):
        miss = Path(attempt['directory']) / implementation.MISSED
        advice = '\n' + miss.read_text().strip() if miss.is_file() else ''
        # Domains on the reference input share its pad; every other domain has its own clock net.
        clocks = len({None if divider is None else name for name, divider in self.design.bindings.items()})
        layout = getattr(self.design, 'layout', None)
        tiles = layout is not None and any(domain != layout.instances[soc].clock
                                           for soc, domains in layout.tile_domains.items() for domain in domains)
        if not self.netlist and clocks > 1:
            crossings = 'tile/fabric and other clock-domain crossings' if tiles else 'clock-domain crossings'
            advice += (f'\nTOOLCHAIN=placebo reads only the literal board constraints, so it times paths between the '
                       f'{clocks} board clocks as synchronous, including {crossings} that Vivado synthesis '
                       'exempts. TOOLCHAIN=vivado-placebo keeps those exceptions.')
        return advice


def soc_synthesis(layout, hierarchy, directory, *, part, architecture, goal, run, environ=None):
    """Run placebo synth on one hierarchy of a SoC into DIRECTORY, or reuse it; return the synthesis record.

    ARCHITECTURE supplies the memory primitives. The key covers the design
    sources and manifests, the architecture's files, the design file (part, top,
    sources), GOAL options and the Placebo and Yosys executables.
    """
    tool = Placebo(output=directory, threads=1, run=run, environ=os.environ if environ is None else environ)
    if tool.frontend not in (None, *FRONTENDS):
        raise ValueError('PLACEBO_FRONTEND must be ' + ' or '.join(FRONTENDS))
    options = implementation.synth_options(goal, STRATEGIES)
    directory.mkdir(parents=True, exist_ok=True)
    toml = directory / 'design.toml'
    sources = layout.synthesis_sources(hierarchy, architecture=architecture)
    write_changed(toml, design_toml(sources=sources, top=layout.synthesis_top(hierarchy),
                                    include_dirs=layout.include_dirs, defines=['SYNTHESIS'], part=part))
    key = implementation.digest([*sources, *layout.files, *layout.manifests, *architecture.inputs(), toml],
                                {'hierarchy': hierarchy, 'options': options, 'tool': tool.synthesis_identity()})
    command = [tool.executable, 'synth', '--design', toml, '--output', directory / tool.synthesis_checkpoint,
               *tool.frontend_options(), *options]
    record = implementation.synthesize(directory, command, key, run=run, checkpoint=tool.synthesis_checkpoint)
    utilization(directory)
    return record
