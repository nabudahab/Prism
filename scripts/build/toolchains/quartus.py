"""Quartus Prime Pro backend: SoC and board synthesis, place-and-route, GLS export, bitstream and programming."""
from pathlib import Path
import re

from scripts.build import implementation, simulators
from scripts.build.manifests import write_changed
from scripts.build.system_platform import _tcl, top_ports
from scripts.build.toolchains import executable_identity, provenance

ROOT = Path(__file__).resolve().parents[3]
QUARTUS_SCRIPTS = ROOT / 'scripts/quartus'
STRATEGIES = QUARTUS_SCRIPTS / 'strategies.toml'
PROJECT_SCRIPT = QUARTUS_SCRIPTS / 'project.tcl'
SYNTHESIS_SCRIPT = QUARTUS_SCRIPTS / 'synthesize.tcl'
BOARD_SYNTHESIS_SCRIPT = QUARTUS_SCRIPTS / 'board_synthesize.tcl'
BOARD_BITSTREAM_SCRIPT = QUARTUS_SCRIPTS / 'board_bitstream.tcl'
CDC_SDC = QUARTUS_SCRIPTS / 'cdc.sdc'
IMPLEMENT_SCRIPT = QUARTUS_SCRIPTS / 'implement.tcl'
TIMING_REPORT_SCRIPT = QUARTUS_SCRIPTS / 'timing_report.tcl'
GATE_LEVEL_SCRIPT = QUARTUS_SCRIPTS / 'gate_level.tcl'
SYNTHESIS_REPORT = 'prism_synth.syn.rpt'
FIT_REPORT = 'prism_synth.fit.rpt'
BOARD_SYNTHESIS_REPORT = 'prism_system.syn.rpt'
BOARD_FIT_REPORT = 'prism_system.fit.rpt'
BOARD_BITSTREAM = 'prism_system.sof'

# shortcut: precompiled Questa Altera FPGA Edition primitive libraries for Agilex families only.
AGILEX_SIM_LIBRARIES = (
    'altera_ver',
    'lpm_ver',
    'sgate_ver',
    'altera_mf_ver',
    'altera_lnsim_ver',
    'tennm_ver',
    'tennm_sm_ver',
)


def sim_libraries(family):
    """Return the precompiled Questa Verilog primitive libraries for FAMILY."""
    if not family or not family.startswith('Agilex'):
        raise ValueError(f'gls: TOOLCHAIN=quartus gate-level simulation supports Agilex families only '
                         f'(got family={family!r})')
    return AGILEX_SIM_LIBRARIES


def quartus_sh(environ=None):
    return simulators.tool('QUARTUS_SH', 'quartus_sh', environ=environ,
                           bin_env='QUARTUS_ROOTDIR', subdir='bin')


def program_command(bitstream, values, environ=None):
    """quartus_pgm argv that loads a .sof image through JTAG."""
    command = [simulators.tool('QUARTUS_PGM', 'quartus_pgm', environ=environ,
                               bin_env='QUARTUS_ROOTDIR', subdir='bin')]
    if 'CABLE' in values:
        command += ['-c', values['CABLE']]
    return [*command, '-m', 'jtag', '-o', f'p;{bitstream}']


def _tcl_path_list(paths, *, root=None):
    """Encode PATHS as space-separated Tcl words, relative to $prism_root when ROOT is given."""
    resolved_root = Path(root).resolve() if root is not None else None
    items = []
    for path in paths:
        resolved = Path(path).resolve()
        if resolved_root is not None and resolved.is_relative_to(resolved_root):
            items.append('[file join $prism_root ' + _tcl(resolved.relative_to(resolved_root).as_posix()) + ']')
        else:
            items.append(_tcl(resolved))
    return ' '.join(items)


def write_sources_tcl(layout, hierarchy, directory, *, architecture, root=ROOT, sources=None):
    """Write sources.tcl for synthesize.tcl using paths relative to ROOT when possible."""
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    if sources is None:
        sources = layout.synthesis_sources(hierarchy, architecture=architecture)
    text = '\n'.join([
        f'set quartus_top {_tcl(layout.synthesis_top(hierarchy))}',
        f'set quartus_peripheral_period {1e9 / layout.peripheral_hz:.3f}',
        f'set quartus_include_dirs [list {_tcl_path_list(layout.include_dirs, root=root)}]',
        f'set quartus_sources [list {_tcl_path_list(sources, root=root)}]',
    ]) + '\n'
    return write_changed(directory / 'sources.tcl', text)


def soc_synthesis(layout, hierarchy, directory, *, part, family, architecture, cpu_mhz, threads, goal, run,
                  generics=(), environ=None):
    """Synthesize one hierarchy of a SoC with Quartus Prime Pro into DIRECTORY, or reuse it."""
    if not family:
        raise ValueError(f'TOOLCHAIN=quartus requires a platform manifest declaring family (part {part})')
    options = implementation.synth_options(goal, STRATEGIES)
    executable = quartus_sh(environ)
    directory = Path(directory)
    sources = layout.synthesis_sources(hierarchy, architecture=architecture)
    sources_tcl = write_sources_tcl(layout, hierarchy, directory, architecture=architecture, sources=sources)
    command = [executable, '-t', SYNTHESIS_SCRIPT, part, family, cpu_mhz, threads, directory,
               hierarchy, *options, *generics]
    key = implementation.digest(
        [*sources, *layout.files, *layout.manifests, *architecture.inputs(), sources_tcl, PROJECT_SCRIPT, SYNTHESIS_SCRIPT,
         CDC_SDC, STRATEGIES],
        {'hierarchy': hierarchy, 'part': part, 'family': family, 'cpu_mhz': cpu_mhz,
         'options': options, 'generics': list(generics), 'threads': threads,
         'tool': executable_identity(executable, '--version')},
    )
    return implementation.synthesize(directory, command, key, run=run, checkpoint=SYNTHESIS_REPORT)


def _invalidate_missing_qdb(directory, report):
    """Unlink REPORT in any attempt missing qdb/ so implementation.implement reruns it."""
    attempts = Path(directory) / 'attempts'
    if attempts.is_dir():
        for target in attempts.iterdir():
            if target.is_dir() and (target / report).is_file() and not (target / 'qdb').is_dir():
                (target / report).unlink()


def soc_route(synthesis_dir, directory, *, synthesis_key, threads, effort, run,
              criterion='internal', extra_sdc=None, environ=None):
    """Place, route and time a synthesized Quartus SoC into DIRECTORY using EFFORT's strategies."""
    executable = quartus_sh(environ)
    synthesis_dir = Path(synthesis_dir)
    directory = Path(directory)

    def command(target, strategy_file):
        argv = [executable, '-t', IMPLEMENT_SCRIPT, 'prism_synth', synthesis_dir, target, threads, strategy_file]
        if extra_sdc is not None:
            argv.append(extra_sdc)
        return argv

    inputs = [synthesis_dir / SYNTHESIS_REPORT, CDC_SDC, IMPLEMENT_SCRIPT, TIMING_REPORT_SCRIPT]
    if extra_sdc is not None:
        inputs.append(Path(extra_sdc))
    _invalidate_missing_qdb(directory, FIT_REPORT)
    return implementation.implement(
        directory, effort, criterion, command, run=run,
        inputs=inputs,
        settings={'synthesis': synthesis_key, 'threads': threads,
                  'tool': executable_identity(executable, '--version')},
        strategies=STRATEGIES, routed=FIT_REPORT,
    )


def write_gls_boundary_sdc(path, cpu_mhz, profile, peripheral_ports=(), peripheral_outputs=()):
    """Write the gate-level bench boundary timing SDC matching scripts/vivado/gate_level.tcl.

    Quartus Prime Pro keeps VIRTUAL_PIN ports in all_inputs, all_outputs and get_ports.
    """
    if profile not in ('registered', 'same_cycle'):
        raise ValueError('Boundary profile must be registered or same_cycle')
    period = 1000.0 / cpu_mhz
    if profile == 'registered':
        input_max = input_min = period / 4.0
        output_max = 0.0
    else:
        input_max = period / 2.0
        input_min = period / 8.0
        output_max = period * 5.0 / 8.0
    expanded = [item for port in peripheral_ports for item in (port, f'{port}[*]')]
    held = ' '.join(['clk', 'peripheral_clk', 'n_rst', 'peripheral_n_rst', *expanded])
    lines = [
        f'# Gate-level boundary profile {profile} for a {period:.6f} ns system_clk period.',
        f'set prism_held [list {held}]',
        'set prism_inputs [remove_from_collection [all_inputs] [get_ports -nowarn $prism_held]]',
        'set prism_in_count [get_collection_size $prism_inputs]',
        'if {$prism_in_count > 0} {',
        f'    set_input_delay -clock system_clk -max {input_max:.6f} $prism_inputs',
        f'    set_input_delay -clock system_clk -min {input_min:.6f} $prism_inputs',
        '}',
        'set prism_outputs [remove_from_collection [all_outputs] [get_ports -nowarn $prism_held]]',
        'set prism_out_count [get_collection_size $prism_outputs]',
        'if {$prism_out_count > 0} {',
        f'    set_output_delay -clock system_clk -max {output_max:.6f} $prism_outputs',
        '    set_output_delay -clock system_clk -min 0.0 $prism_outputs',
        '}',
        'post_message -type info "PRISM_GLS_BOUNDARY: constrained $prism_in_count input(s) and $prism_out_count output(s)"',
    ]
    expanded_outputs = [item for port in peripheral_outputs for item in (port, f'{port}[*]')]
    if expanded_outputs:
        periph = ' '.join(expanded_outputs)
        lines += [
            f'set prism_periph_outputs [get_ports -nowarn {{{periph}}}]',
            'if {[get_collection_size $prism_periph_outputs] > 0} {',
            '    set_output_delay -clock peripheral_clk -max 0.0 $prism_periph_outputs',
            '    set_output_delay -clock peripheral_clk -min 0.0 $prism_periph_outputs',
            '}',
        ]
    return write_changed(Path(path), '\n'.join(lines) + '\n')


def export_netlist(project_dir, netlist_dir, snapshot, *, run, environ=None):
    """Export and gzip a Quartus functional gate-level Verilog netlist via quartus_eda."""
    netlist_dir = Path(netlist_dir)
    netlist_dir.mkdir(parents=True, exist_ok=True)
    executable = quartus_sh(environ)
    run([executable, '-t', GATE_LEVEL_SCRIPT, project_dir, netlist_dir, snapshot],
        cwd=netlist_dir, log=netlist_dir / 'run.log', check=True)
    implementation.compress_file(netlist_dir / 'netlist.v')


def write_board_timing_sdc(design, directory):
    """Write Quartus-specific board timing exceptions (uncertainty, CDC, reset, UART bridge)."""
    min_period = min(1000.0 / source.mhz for source in design.board.clocks)
    crossing = int(any(soc.clock != soc.peripheral_clock for soc in design.layout.instances.values()))
    lines = [
        '# Quartus board clock uncertainty, CDC, reset and UART-bridge exceptions.',
        f"set_clock_uncertainty -add -from [get_clocks *] -to [get_clocks *] {design.clock['uncertainty_ns']}",
        f'set prism_cdc_bound {min_period:.3f}',
        f'set prism_mmio_crossing {crossing}',
        'source ' + _tcl(CDC_SDC),
        'prism_false_path_pins {*domain_*_release[*]|clrn} 1',
    ]
    if getattr(design.layout, 'uart_bridges', {}):
        lines += [
            'prism_false_path_pins {*_restart_sync[0]|d} 1',
            'prism_false_path_pins {*_cpu_release[*]|clrn} 1',
            f'prism_false_path_pins {{*_peripheral_release[*]|clrn}} {crossing}',
        ]
        if design.clock.get('reset_release'):
            lines.append('prism_false_path_pins {*_cold_release[*]|clrn} 1')
    return write_changed(Path(directory) / 'board_timing.sdc', '\n'.join(lines) + '\n')


def write_board_config(design, directory, goal, timing_sdc):
    """Write board_config.tcl for board_synthesize.tcl beside the Quartus board directory."""
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    options = implementation.synth_options(goal, STRATEGIES)
    opt_mode = options[0].replace('_', ' ')
    rates = {source.domain: source.mhz for source in design.board.clocks}
    output_mhz = [f'{rates[name]:.6f}' for name in design.generated]
    input_mhz = f"{design.clock['input_hz'] / 1_000_000:.6f}"
    text = '\n'.join([
        f'set quartus_part {_tcl(design.part)}',
        f"set quartus_family {_tcl(design.platform['family'])}",
        f'set quartus_top {_tcl(design.top)}',
        f'set quartus_opt_mode {_tcl(opt_mode)}',
        f'set quartus_qsf {_tcl(Path(design.qsf).resolve())}',
        f'set quartus_sdc {_tcl(Path(design.xdc).resolve())}',
        f'set quartus_timing_sdc {_tcl(Path(timing_sdc).resolve())}',
        f'set quartus_spi_count {len(design.spi_bindings)}',
        f"set quartus_clock_primitive {_tcl(design.clock['primitive'])}",
        f"set quartus_reset_release {_tcl(design.clock.get('reset_release', ''))}",
        f"set quartus_input_port {_tcl(design.clock['input_port'])}",
        f'set quartus_input_mhz {_tcl(input_mhz)}',
        'set quartus_output_mhz [list ' + ' '.join(_tcl(rate) for rate in output_mhz) + ']',
        f'set quartus_include_dirs [list {_tcl_path_list(design.layout.include_dirs)}]',
        f'set quartus_sources [list {_tcl_path_list(design.sources)}]',
    ]) + '\n'
    return write_changed(directory / 'board_config.tcl', text)


def _qsf_pin_assignments(text):
    """Return (located_pads, standard_pads) declared in QSF TEXT."""
    locations, standards = set(), set()
    for line in text.splitlines():
        line = line.split('#', 1)[0].strip()
        if not line:
            continue
        loc = re.search(r'^set_location_assignment\s+\S+\s+-to\s+["{]?([^\s"{}]+)["}]?', line)
        if loc:
            locations.add(loc.group(1))
        std = re.search(
            r'^set_instance_assignment\s+-name\s+IO_STANDARD\s+(?:"[^"]+"|\S+)\s+-to\s+["{]?([^\s"{}]+)["}]?',
            line,
        )
        if std:
            standards.add(std.group(1))
    return locations, standards


class Quartus:
    """TOOLCHAIN=quartus: Altera Quartus Prime Pro board backend."""
    name = 'quartus'
    label = 'Quartus'
    criterion = 'all'
    timing_check = 'setup-hold'
    strategies_path = STRATEGIES
    routed_artifact = BOARD_FIT_REPORT
    synthesis_checkpoint = BOARD_SYNTHESIS_REPORT
    bitstream_artifact = BOARD_BITSTREAM
    reports = ('timing_summary.rpt', BOARD_FIT_REPORT, 'summary.txt')

    def __init__(self, *, output, threads, run, environ):
        self.output, self.threads, self.run = output, threads, run
        self.executable = quartus_sh(environ)
        self._identity = None
        self.directory = self.files = self.goal = None

    def identity(self):
        if self._identity is None:
            self._identity = executable_identity(self.executable, '--version')
        return self._identity

    def version(self):
        lines = [line.strip() for line in (self.identity().get('version') or '').splitlines() if line.strip()]
        for line in lines:
            if line.startswith('Version '):
                return line
        return lines[0] if lines else 'unavailable'

    def check(self, design):
        if design.platform.get('toolchain', 'vivado') != 'quartus' or not design.platform.get('family'):
            raise ValueError(f'TOOLCHAIN=quartus requires an Altera platform manifest declaring toolchain = "quartus" '
                             f'and family (selected platform: {design.board.platform})')
        if design.memory_controller:
            raise ValueError('TOOLCHAIN=quartus rejects external memory controllers')
        if any(domain != design.layout.instances[soc].clock
               for soc, domains in design.layout.tile_domains.items() for domain in domains):
            raise ValueError('TOOLCHAIN=quartus rejects cross-domain tile_clocks')
        if any(domain != design.layout.instances[soc].peripheral_clock
               for soc, domains in design.layout.device_domains.items() for domain in domains):
            raise ValueError('TOOLCHAIN=quartus rejects cross-domain device_clocks')
        pads = [port if width == 1 else f'{port}[{bit}]'
                for port, width in top_ports(design).items() for bit in range(width)]
        locations, standards = _qsf_pin_assignments(design.qsf.read_text())
        missing_loc = [pad for pad in pads if pad not in locations]
        missing_std = [pad for pad in pads if pad not in standards]
        if missing_loc or missing_std:
            problems = []
            if missing_loc:
                problems.append('missing pin location for ' + ', '.join(missing_loc))
            if missing_std:
                problems.append('missing IO_STANDARD for ' + ', '.join(missing_std))
            raise ValueError(f'TOOLCHAIN=quartus board QSF is incomplete: {"; ".join(problems)}')

    def write(self, design, stage, goal):
        self.goal = goal
        self.directory = design.directory / 'quartus'
        timing_sdc = write_board_timing_sdc(design, self.directory)
        config = write_board_config(design, self.directory, goal, timing_sdc)
        synthesis_inputs = [*design.inputs, timing_sdc, config, PROJECT_SCRIPT,
                            BOARD_SYNTHESIS_SCRIPT, CDC_SDC, STRATEGIES]
        inputs = list(synthesis_inputs)
        if stage != 'synth':
            inputs += [IMPLEMENT_SCRIPT, TIMING_REPORT_SCRIPT]
        if stage == 'bitstream':
            inputs.append(BOARD_BITSTREAM_SCRIPT)
        record_path = provenance(design, self.directory, stage, inputs, toolchain=self.name)
        self.files = {'config': config, 'timing_sdc': timing_sdc,
                      'synthesis_inputs': synthesis_inputs, 'manifest': record_path}
        return self.files

    def synthesize(self):
        checkpoint = self.directory / self.synthesis_checkpoint
        if checkpoint.is_file() and not (self.directory / 'qdb').is_dir():
            checkpoint.unlink()
        _invalidate_missing_qdb(self.directory / 'implementation', self.routed_artifact)
        key = implementation.digest(
            self.files['synthesis_inputs'],
            {'goal': self.goal, 'threads': self.threads, 'tool': self.identity()},
        )
        command = [self.executable, '-t', BOARD_SYNTHESIS_SCRIPT, self.directory, self.threads]
        return implementation.synthesize(self.directory, command, key, run=self.run,
                                         checkpoint=self.synthesis_checkpoint)

    def attempt_command(self, target, strategy_file):
        return [self.executable, '-t', IMPLEMENT_SCRIPT, 'prism_system', self.directory,
                target, self.threads, strategy_file]

    def attempt_inputs(self):
        return [self.directory / self.synthesis_checkpoint, self.files['config'],
                self.files['timing_sdc'], CDC_SDC, IMPLEMENT_SCRIPT, TIMING_REPORT_SCRIPT]

    def strategy_names(self, effort):
        return None

    def export(self, attempt, image):
        target = Path(attempt['directory'])
        returncode, _ = self.run(
            [self.executable, '-t', BOARD_BITSTREAM_SCRIPT, target, self.threads, image],
            target, target / 'bitstream.log',
        )
        if returncode == 0 and image.is_file():
            return True
        image.unlink(missing_ok=True)
        return False

    def timing_advice(self, attempt):
        return ''
