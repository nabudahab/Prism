"""Vivado backend: board-top Tcl, synthesis, place-and-route attempts, bitstream export and programming.

write_board() renders a BoardDesign into board/synthesize.tcl,
implement.tcl and bitstream.tcl and the provenance record board/manifest.json.
synthesize.tcl reads the design, applies the board XDC and the CDC, reset and
UART-bridge exceptions of scripts/vivado/, and writes post_synth.dcp beside
itself. implement.tcl reopens that checkpoint, so the attempts inherit every
constraint applied during synthesis.
"""
from dataclasses import asdict
import hashlib
import json
import os
from pathlib import Path

from scripts.build import implementation
from scripts.build.manifests import write_changed
from scripts.build.system_platform import ControllerClock, _tcl, clock_endpoint

ROOT = Path(__file__).resolve().parents[3]
VIVADO_SCRIPTS = ROOT / 'scripts/vivado'


def guarded(lines):
    """Wrap Tcl LINES so any error exits 1.

    Vivado can exit successfully after a top-level Tcl error; an explicit exit
    keeps orchestration from reporting a missing artifact as a pass. Status 1
    with timing_miss.txt is how implementation.py recognizes a timing miss.
    """
    script = 'if {[catch {\n' + '\n'.join(lines) + '\n} message options]} {\n'
    return script + 'puts stderr $message\nputs stderr [dict get $options -errorinfo]\nexit 1\n}\nexit 0\n'


def clock_lines(design):
    """Tcl that sets the domain records and divider grid that report_system_clocks reads."""
    layout, clock = design.layout, design.clock
    domain_records = []
    for name, divider in design.bindings.items():
        endpoint = clock_endpoint(clock, name, divider, quiet=True)
        # A tile on its own clock owns that domain as <soc>.tile<slot>.
        owners = ' '.join([soc.name for soc in layout.instances.values() if soc.clock == name] +
                          [f'{soc}.tile{slot}' for soc, domains in layout.tile_domains.items()
                           for slot, domain in enumerate(domains)
                           if domain == name and domain != layout.instances[soc].clock])
        fixed = int(isinstance(divider, ControllerClock) or any(
            domain == name and requirement and requirement['min_hz'] == requirement['max_hz']
            for domain, _, requirement in design.requirements))
        used = int(any(soc.peripheral_clock == name for soc in layout.instances.values()))
        requested = next(source.mhz for source in design.board.clocks if source.domain == name)
        domain_records.append(f'[list {_tcl(name)} [get_clocks -quiet -of_objects [{endpoint}]] '
                              f'{requested:.15g} {_tcl(owners)} {fixed} {used}]')
    return ['set system_clock_domains [list ' + ' '.join(domain_records) + ']',
            f"set system_clock_grid [list {clock['vco_hz'] / 1_000_000:g} "
            f"{clock['min_divider']} {clock['max_divider']}]"]


def synthesis_script(design, goal, *, exports=()):
    """Lines of the board synthesis script and the files that determine its checkpoint.

    The script writes post_synth.dcp and its reports in its own directory,
    then runs each Tcl line of EXPORTS there.
    """
    layout = design.layout
    # Constrain reviewed CDC endpoints individually; retain inter-domain timing
    # for the MMIO bundles and timing between IRQ synchronizer stages.
    lines = ['# Hardware operation; no application images are selected.',
             'set output [file dirname [file normalize [info script]]]',
             'create_project -in_memory -part ' + _tcl(design.part)]
    if design.ip_inputs:
        lines.append('source ' + _tcl(design.ip_inputs[0]))
    if layout.include_dirs:
        lines.append('set_property include_dirs [list ' + ' '.join(map(_tcl, layout.include_dirs)) +
                     '] [current_fileset]')
    if design.memory_controller:
        # The controller RTL reads its initialization images by name.
        lines += [f'file copy -force {_tcl(image)} $output' for image in design.init_files]
        lines.append('cd $output')
    lines += [('read_verilog ' if Path(path).suffix == '.v' else 'read_verilog -sv ') + _tcl(path)
              for path in design.sources]
    lines += [f'synth_design -top {design.top} -part ' + _tcl(design.part) + ' -flatten_hierarchy rebuilt' +
              ''.join(' ' + word for word in implementation.synth_options(goal)),
              'read_xdc ' + _tcl(design.xdc),
              'source ' + _tcl(VIVADO_SCRIPTS / 'mmio_cdc.tcl'),
              'constrain_mmio_cdc',
              'source ' + _tcl(VIVADO_SCRIPTS / 'tile_cdc.tcl'),
              'constrain_tile_cdc',
              'source ' + _tcl(VIVADO_SCRIPTS / 'interrupt_cdc.tcl'),
              'constrain_interrupt_cdc',
              'source ' + _tcl(VIVADO_SCRIPTS / 'soc_reset.tcl'),
              'constrain_soc_reset',
              'source ' + _tcl(VIVADO_SCRIPTS / 'physical_io.tcl'),
              f"assert_board_constraints {design.clock['input_port']}",
              'source ' + _tcl(VIVADO_SCRIPTS / 'system_clocks.tcl')]
    # See report_system_clocks for the domain record and divider grid.
    lines += [*clock_lines(design),
              'set clock_summary [report_system_clocks $output post_synth $system_clock_domains {*}$system_clock_grid]',
              'write_checkpoint -force [file join $output post_synth.dcp]',
              'report_timing_summary -file [file join $output timing_summary.rpt]',
              'report_utilization -hierarchical -file [file join $output utilization.rpt]',
              *exports]
    inputs = [VIVADO_SCRIPTS / 'mmio_cdc.tcl', VIVADO_SCRIPTS / 'tile_cdc.tcl', VIVADO_SCRIPTS / 'interrupt_cdc.tcl',
              VIVADO_SCRIPTS / 'soc_reset.tcl', VIVADO_SCRIPTS / 'physical_io.tcl', VIVADO_SCRIPTS / 'system_clocks.tcl']
    if getattr(layout, 'uart_bridges', {}):
        # A retained bridge flag crosses into each independent CPU domain.
        # Exempt only the first level-sampler D and local async-reset pins.
        position = lines.index('constrain_mmio_cdc') + 1
        lines[position:position] = ['source ' + _tcl(VIVADO_SCRIPTS / 'system_uart.tcl'), 'constrain_system_uart']
        inputs.append(VIVADO_SCRIPTS / 'system_uart.tcl')
    return lines, inputs


def provenance(design, directory, stage, inputs, **fields):
    """Write directory/manifest.json: the board binding, STAGE and the sha256 of every input."""
    record = {'board': asdict(design.board), 'stage': stage, **fields,
              'inputs': {str(path): hashlib.sha256(Path(path).read_bytes()).hexdigest() for path in inputs}}
    path = directory / 'manifest.json'
    write_changed(path, json.dumps(record, indent=2) + '\n')
    return path


def write_board(design, *, stage, goal):
    """Write the Vivado scripts of STAGE beside the board design; return their paths and the top name.

    Returns source, xdc, synthesis_tcl, tcl (the place-and-route script),
    bitstream_tcl, synthesis_inputs (the files that determine the synthesized
    checkpoint), manifest and top. tcl takes the arguments threads, attempt
    directory and strategy file; bitstream_tcl takes threads, routed
    checkpoint and bitstream path.
    """
    output = design.directory
    # Each operation keeps its Tcl so validation preserves built inputs. route
    # and bitstream share one implementation script, so they share attempts.
    script_name = 'synthesize.tcl' if stage == 'synth' else 'implement.tcl'
    synthesis_tcl, tcl, bitstream_tcl = [output / name for name in ('synthesize.tcl', script_name, 'bitstream.tcl')]
    synth_lines, script_inputs = synthesis_script(design, goal)
    # The implementation script reopens the checkpoint, whose saved constraints
    # include every CDC and board constraint applied above. timing.json is
    # written before the timing assertion so a failed attempt still reports
    # its slack.
    implement_lines = ['# Hardware operation; places and routes post_synth.dcp with one strategy.',
                       'lassign $argv threads output strategy_file',
                       'set_param general.maxThreads $threads',
                       'set output [file normalize $output]',
                       'file mkdir $output',
                       'file delete -force [file join $output prism_system.bit]',
                       'open_checkpoint ' + _tcl(output / 'post_synth.dcp'),
                       'source ' + _tcl(VIVADO_SCRIPTS / 'system_clocks.tcl'),
                       'source ' + _tcl(VIVADO_SCRIPTS / 'strategy_steps.tcl'),
                       'source [file normalize $strategy_file]',
                       *clock_lines(design),
                       'run_strategy_steps $prism_place_steps',
                       'run_strategy_steps $prism_route_steps',
                       'write_checkpoint -force [file join $output post_route.dcp]',
                       'report_timing_summary -report_unconstrained -check_timing_verbose -file [file join $output timing_summary.rpt]',
                       'report_timing -delay_type max -max_paths 10 -file [file join $output setup_paths.rpt]',
                       'report_timing -delay_type min -max_paths 10 -file [file join $output hold_paths.rpt]',
                       'report_route_status -file [file join $output route_status.rpt]',
                       'report_utilization -file [file join $output utilization.rpt]',
                       'report_drc -file [file join $output drc.rpt]',
                       'write_timing_result $output $prism_strategy',
                       'set clock_summary [report_system_clocks $output post_route $system_clock_domains {*}$system_clock_grid]',
                       'assert_system_timing $output $clock_summary']
    # The caller runs this only on the routed checkpoint of an attempt that
    # passed the assertion above.
    bitstream_lines = ['# Hardware operation; writes the bitstream of a routed checkpoint.',
                       'lassign $argv threads checkpoint bitstream',
                       'set_param general.maxThreads $threads',
                       'file delete -force $bitstream',
                       'open_checkpoint $checkpoint',
                       'write_bitstream -force $bitstream']
    write_changed(synthesis_tcl, guarded(synth_lines))
    synthesis_inputs = [*design.inputs, *script_inputs, synthesis_tcl]
    inputs = list(synthesis_inputs)
    if stage != 'synth':
        write_changed(tcl, guarded(implement_lines))
        inputs += [tcl, implementation.TABLE, VIVADO_SCRIPTS / 'strategy_steps.tcl']
    if stage == 'bitstream':
        write_changed(bitstream_tcl, guarded(bitstream_lines))
        inputs.append(bitstream_tcl)
    record_path = provenance(design, output, stage, inputs)
    return {'source': design.source, 'xdc': design.xdc, 'tcl': tcl, 'synthesis_tcl': synthesis_tcl,
            'bitstream_tcl': bitstream_tcl, 'synthesis_inputs': synthesis_inputs, 'manifest': record_path,
            'top': design.top}


def program_command(bitstream, values, environ=None):
    """Vivado batch argv that programs BITSTREAM through the hardware server; run it in the program directory."""
    environ = os.environ if environ is None else environ
    return [environ.get('VIVADO', 'vivado'), '-mode', 'batch', '-notrace', '-nojournal',
            '-log', 'program_board.log', '-source', VIVADO_SCRIPTS / 'program_board.tcl',
            '-tclargs', bitstream, values.get('HW_TARGET', '*'), values.get('HW_SERVER', 'localhost:3121')]


class Vivado:
    """TOOLCHAIN=vivado: board synthesis and implementation in the board directory itself."""
    name = 'vivado'
    label = 'Vivado'
    criterion = 'all'
    timing_check = 'setup-hold'
    strategies_path = implementation.TABLE
    routed_artifact = implementation.ROUTED
    synthesis_checkpoint = 'post_synth.dcp'
    reports = ('timing_summary.rpt', 'utilization.rpt', 'route_status.rpt', 'drc.rpt')

    def __init__(self, *, output, threads, run, environ):
        self.output, self.threads, self.run = output, threads, run
        self.executable = environ.get('VIVADO', 'vivado')
        self._identity = None
        self.design = self.directory = self.files = None
        self.key = None

    def identity(self):
        if self._identity is None:
            self._identity = implementation.vivado_identity(self.executable)
        return self._identity

    def version(self):
        text = self.identity().get('version')
        return text.splitlines()[0] if text else 'unavailable'

    def check(self, design):
        """Vivado builds board designs targeting Vivado-compatible platforms."""
        if design.platform.get('toolchain', 'vivado') == 'quartus':
            raise ValueError(f'TOOLCHAIN=vivado cannot build Quartus platform {design.board.platform}; '
                             'use TOOLCHAIN=quartus')

    def write(self, design, stage, goal):
        self.design, self.directory = design, design.directory
        self.files = write_board(design, stage=stage, goal=goal)
        return self.files

    def synthesize(self):
        # The launcher sets the thread count, which leaves the synthesis
        # script and its key independent of THREADS.
        launcher = self.output / 'vivado.tcl'
        launcher.write_text(f'set_param general.maxThreads {self.threads}\n'
                            f'source {{{self.files["synthesis_tcl"]}}}\n')
        self.key = implementation.digest(self.files['synthesis_inputs'], {'tool': self.identity()})
        return implementation.synthesize(
            self.directory, [self.executable, '-mode', 'batch', '-source', launcher, '-log',
                             self.directory / 'vivado.log', '-journal', self.directory / 'vivado.jou'],
            self.key, run=self.run)

    def attempt_command(self, target, strategy_file):
        return [self.executable, '-mode', 'batch', '-log', target / 'vivado.log', '-journal', target / 'vivado.jou',
                '-source', self.files['tcl'], '-tclargs', self.threads, target, strategy_file]

    def attempt_inputs(self):
        return [self.directory / 'post_synth.dcp', self.files['tcl'], VIVADO_SCRIPTS / 'system_clocks.tcl',
                VIVADO_SCRIPTS / 'strategy_steps.tcl']

    def strategy_names(self, effort):
        return None

    def export(self, attempt, image):
        # A failed export removes its image, so the image left belongs to the kept attempt.
        target = Path(attempt['directory'])
        returncode, _ = self.run([self.executable, '-mode', 'batch', '-nojournal', '-log',
                                  target / 'bitstream.vivado.log', '-source', self.files['bitstream_tcl'],
                                  '-tclargs', self.threads, target / 'post_route.dcp', image],
                                 target, target / 'bitstream.log')
        if returncode == 0 and image.is_file():
            return True
        image.unlink(missing_ok=True)
        return False

    def timing_advice(self, attempt):
        return ''
