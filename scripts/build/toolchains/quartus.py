"""Quartus Prime Pro backend: SoC synthesis and programmer integration for Altera FPGAs.

shortcut: board-level Quartus place-and-route, IOPLL/Reset Release IP, and
bitstream export require board pinout fragments and will be added in the board
phase; SoC synthesis works today.
"""
from pathlib import Path

from scripts.build import implementation, simulators
from scripts.build.manifests import write_changed
from scripts.build.system_platform import _tcl
from scripts.build.toolchains import executable_identity

ROOT = Path(__file__).resolve().parents[3]
QUARTUS_SCRIPTS = ROOT / 'scripts/quartus'
STRATEGIES = QUARTUS_SCRIPTS / 'strategies.toml'
SYNTHESIS_SCRIPT = QUARTUS_SCRIPTS / 'synthesize.tcl'
SYNTHESIS_REPORT = 'prism_synth.syn.rpt'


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


def soc_synthesis(layout, hierarchy, directory, *, part, family, cpu_mhz, threads, goal, run, environ=None):
    """Synthesize one hierarchy of a SoC with Quartus Prime Pro into DIRECTORY, or reuse it."""
    if not family:
        raise ValueError(f'TOOLCHAIN=quartus requires a platform manifest declaring family (part {part})')
    options = implementation.synth_options(goal, STRATEGIES)
    quartus_sh = simulators.tool('QUARTUS_SH', 'quartus_sh', environ=environ,
                                 bin_env='QUARTUS_ROOTDIR', subdir='bin')
    directory = Path(directory)
    sources_tcl = write_sources_tcl(layout, hierarchy, directory)
    command = [quartus_sh, '-t', SYNTHESIS_SCRIPT, part, family, cpu_mhz, threads, directory, hierarchy, *options]
    key = implementation.digest(
        [*layout.files, *layout.manifests, sources_tcl, SYNTHESIS_SCRIPT, STRATEGIES],
        {'hierarchy': hierarchy, 'part': part, 'family': family, 'cpu_mhz': cpu_mhz,
         'options': options, 'threads': threads, 'tool': executable_identity(quartus_sh, '--version')},
    )
    return implementation.synthesize(directory, command, key, run=run, checkpoint=SYNTHESIS_REPORT)


class Quartus:
    """TOOLCHAIN=quartus: Altera Quartus Prime Pro backend."""
    name = 'quartus'
    label = 'Quartus'

    def __init__(self, *, output, threads, run, environ):
        self.output, self.threads, self.run = output, threads, run
        self.executable = simulators.tool('QUARTUS_SH', 'quartus_sh', environ=environ,
                                          bin_env='QUARTUS_ROOTDIR', subdir='bin')

    def check(self, design):
        if design.platform.get('toolchain', 'vivado') != 'quartus' or not design.platform.get('family'):
            raise ValueError(f'TOOLCHAIN=quartus requires an Altera platform manifest declaring toolchain = "quartus" '
                             f'and family (selected platform: {design.board.platform})')
        raise ValueError('TOOLCHAIN=quartus board builds are not implemented yet; use SoC make synth with PLATFORM='
                         f'{design.board.platform}')
