"""Quartus Prime Pro backend: SoC synthesis, place-and-route, gate-level netlist export, and programming.

shortcut: board-level place-and-route, IOPLL/Reset Release IP and bitstream
export need board pinout fragments.
"""
from pathlib import Path
import shutil

from scripts.build import implementation, simulators
from scripts.build.manifests import write_changed
from scripts.build.system_platform import _tcl
from scripts.build.toolchains import executable_identity

ROOT = Path(__file__).resolve().parents[3]
QUARTUS_SCRIPTS = ROOT / 'scripts/quartus'
STRATEGIES = QUARTUS_SCRIPTS / 'strategies.toml'
SYNTHESIS_SCRIPT = QUARTUS_SCRIPTS / 'synthesize.tcl'
CDC_SDC = QUARTUS_SCRIPTS / 'cdc.sdc'
IMPLEMENT_SCRIPT = QUARTUS_SCRIPTS / 'implement.tcl'
TIMING_REPORT_SCRIPT = QUARTUS_SCRIPTS / 'timing_report.tcl'
GATE_LEVEL_SCRIPT = QUARTUS_SCRIPTS / 'gate_level.tcl'
SYNTHESIS_REPORT = 'prism_synth.syn.rpt'
FIT_REPORT = 'prism_synth.fit.rpt'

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


def write_sources_tcl(layout, hierarchy, directory, *, root=ROOT):
    """Write sources.tcl for synthesize.tcl using paths relative to ROOT when possible."""
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    root = Path(root).resolve()

    def encode(path):
        resolved = Path(path).resolve()
        if resolved.is_relative_to(root):
            return '[file join $prism_root ' + _tcl(resolved.relative_to(root).as_posix()) + ']'
        return _tcl(resolved)

    includes = ' '.join(encode(path) for path in layout.include_dirs)
    sources = ' '.join(encode(path) for path in layout.synthesis_sources(hierarchy))
    text = '\n'.join([
        f'set quartus_top {_tcl(layout.synthesis_top(hierarchy))}',
        f'set quartus_include_dirs [list {includes}]',
        f'set quartus_sources [list {sources}]',
    ]) + '\n'
    return write_changed(directory / 'sources.tcl', text)


def soc_synthesis(layout, hierarchy, directory, *, part, family, cpu_mhz, threads, goal, run,
                  generics=(), environ=None):
    """Synthesize one hierarchy of a SoC with Quartus Prime Pro into DIRECTORY, or reuse it."""
    if not family:
        raise ValueError(f'TOOLCHAIN=quartus requires a platform manifest declaring family (part {part})')
    options = implementation.synth_options(goal, STRATEGIES)
    executable = quartus_sh(environ)
    directory = Path(directory)
    sources_tcl = write_sources_tcl(layout, hierarchy, directory)
    command = [executable, '-t', SYNTHESIS_SCRIPT, part, family, cpu_mhz, threads, directory,
               hierarchy, *options, *generics]
    key = implementation.digest(
        [*layout.files, *layout.manifests, sources_tcl, SYNTHESIS_SCRIPT, CDC_SDC, STRATEGIES],
        {'hierarchy': hierarchy, 'part': part, 'family': family, 'cpu_mhz': cpu_mhz,
         'options': options, 'generics': list(generics), 'threads': threads,
         'tool': executable_identity(executable, '--version')},
    )
    return implementation.synthesize(directory, command, key, run=run, checkpoint=SYNTHESIS_REPORT)


def soc_route(synthesis_dir, directory, *, synthesis_key, threads, effort, run,
              criterion='internal', extra_sdc=None, environ=None):
    """Place, route and time a synthesized Quartus SoC into DIRECTORY using EFFORT's strategies."""
    executable = quartus_sh(environ)
    synthesis_dir = Path(synthesis_dir)
    directory = Path(directory)

    def command(target, strategy_file):
        argv = [executable, '-t', IMPLEMENT_SCRIPT, synthesis_dir, target, threads, strategy_file]
        if extra_sdc is not None:
            argv.append(extra_sdc)
        return argv

    inputs = [synthesis_dir / SYNTHESIS_REPORT, CDC_SDC, IMPLEMENT_SCRIPT, TIMING_REPORT_SCRIPT]
    if extra_sdc is not None:
        inputs.append(Path(extra_sdc))
    attempts = directory / 'attempts'
    if attempts.is_dir():
        for target in attempts.iterdir():
            if target.is_dir() and (target / FIT_REPORT).is_file() and not (target / 'qdb').is_dir():
                (target / FIT_REPORT).unlink()
    kept = implementation.implement(
        directory, effort, criterion, command, run=run,
        inputs=inputs,
        settings={'synthesis': synthesis_key, 'threads': threads,
                  'tool': executable_identity(executable, '--version')},
        strategies=STRATEGIES, routed=FIT_REPORT,
    )
    if attempts.is_dir():
        for target in attempts.iterdir():
            if target.is_dir() and target.name != kept['strategy']:
                for scratch in ('qdb', 'dni'):
                    shutil.rmtree(target / scratch, ignore_errors=True)
    return kept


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


class Quartus:
    """TOOLCHAIN=quartus: Altera Quartus Prime Pro backend."""
    name = 'quartus'
    label = 'Quartus'

    def __init__(self, *, output, threads, run, environ):
        self.output, self.threads, self.run = output, threads, run
        self.executable = quartus_sh(environ)

    def check(self, design):
        if design.platform.get('toolchain', 'vivado') != 'quartus' or not design.platform.get('family'):
            raise ValueError(f'TOOLCHAIN=quartus requires an Altera platform manifest declaring toolchain = "quartus" '
                             f'and family (selected platform: {design.board.platform})')
        raise ValueError('TOOLCHAIN=quartus board builds are not implemented yet; use SoC make synth/route/gls with '
                         f'PLATFORM={design.board.platform}')
