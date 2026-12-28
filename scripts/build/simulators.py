"""Compile and run SystemVerilog benches with Verilator, Xsim or Questa.

All callers supply the same vendor-neutral job inputs (sources, include_dirs,
search_dirs, defines, top, parameters, plusargs) and each simulator formats
its own flags.
"""
import os
from pathlib import Path
import re
import shutil

from scripts.build.artifacts import MODEL_WARNINGS, compiler_flags, model_directory, verilator_jobs

NAMES = ('verilator', 'xsim', 'questa')
DEFAULT = 'verilator'
GUI_SUPPORTED = ('xsim', 'questa')

ERROR_PATTERN = re.compile(r'(?m)^(?:Fatal:|FATAL_ERROR:|Error:|ERROR:|(?:#\s*)?\*\*\s*(?:Fatal|Error):)')


def tool(variable, default, *, environ=None, bin_env=None, subdir=None):
    """Resolve an executable from VARIABLE, optional BIN_ENV[/SUBDIR], or PATH."""
    environ = os.environ if environ is None else environ
    if variable in environ and environ[variable]:
        return environ[variable]
    if bin_env and environ.get(bin_env):
        base = Path(environ[bin_env]) / subdir if subdir else Path(environ[bin_env])
        candidate = base / default
        if candidate.is_file():
            return str(candidate)
    return default


def error_seen(text):
    """True when simulator output contains a fatal or error diagnostic line."""
    return bool(ERROR_PATTERN.search(text))


def pass_seen(text, top=None):
    """Match a PASS marker, optionally for one top, without counting words such as BYPASS."""
    marker = 'PASS' if top is None else 'PASS ' + top
    return bool(re.search(r'\b' + re.escape(marker) + r'\b', text))


def normalize_log(simulator, text):
    """Strip simulator transcript prefixes so bench log parsers see plain lines."""
    if simulator != 'questa':
        return text
    return re.sub(r'(?m)^# ', '', text)


def verilator_design_flags(*, search_dirs=(), include_dirs=(), defines=(), top, parameters=None):
    """Return Verilator include, search, define, top and parameter flags."""
    search = list(dict.fromkeys(str(directory) for directory in search_dirs))
    extra_includes = list(dict.fromkeys(str(directory) for directory in include_dirs))
    plain_defines = [_plain_define(item) for item in defines]
    return [
        *[arg for directory in search for arg in ('-I' + directory, '-y', directory)],
        *[f'+define+{item}' for item in plain_defines],
        *[f'-I{directory}' for directory in extra_includes],
        '--top-module', top,
        *[f'-G{key}={value}' for key, value in sorted((parameters or {}).items())],
    ]


def cleanup(simulator, out):
    """Remove scratch simulator artifacts created in OUT during a batch run."""
    out = Path(out)
    if simulator == 'xsim':
        for name in ('xsim.dir', '.Xil'):
            shutil.rmtree(out / name, ignore_errors=True)
        for path in out.glob('*.wdb'):
            path.unlink(missing_ok=True)
    elif simulator == 'questa':
        shutil.rmtree(out / 'work', ignore_errors=True)
        for name in ('transcript', 'vsim.wlf', 'modelsim.ini'):
            (out / name).unlink(missing_ok=True)


def _plain_define(define):
    """Strip +define+ or -D prefix so each simulator adds its own."""
    if define.startswith('+define+'):
        return define[len('+define+'):]
    if define.startswith('-D'):
        return define[2:]
    return define


def build_stages(simulator, *, sources, include_dirs=(), search_dirs=(), defines=(), top,
                 parameters=None, plusargs=(), out, gui=False, verilator_waivers=(),
                 model_root=None, preflight_params=False, timescale='1ns/1ps', environ=None):
    """Return (stages, model_dir) for SIMULATOR, where stages is [(name, argv), ...].

    search_dirs supply library and include directories (Verilator gets -I and -y;
    Xsim and Questa get include directories). include_dirs supply additional
    include-only directories such as the bench directory.
    """
    if simulator not in NAMES:
        raise ValueError('SIMULATOR must be one of ' + ', '.join(NAMES))
    if gui and simulator not in GUI_SUPPORTED:
        raise ValueError('GUI requires SIMULATOR=' + ' or SIMULATOR='.join(GUI_SUPPORTED))
    environ = os.environ if environ is None else environ
    parameters = dict(parameters or {})
    search = list(dict.fromkeys(str(directory) for directory in search_dirs))
    extra_includes = list(dict.fromkeys(str(directory) for directory in include_dirs))
    all_includes = list(dict.fromkeys([*search, *extra_includes]))
    plain_defines = [_plain_define(item) for item in defines]
    formatted_plusargs = ['+' + item.removeprefix('+') for item in plusargs]
    source_paths = [str(path) for path in sources]

    verilator = tool('VERILATOR', 'verilator', environ=environ)
    verilator_design = verilator_design_flags(
        search_dirs=search, include_dirs=extra_includes, defines=plain_defines,
        top=top, parameters=parameters,
    )
    waivers = ['-Wno-' + warning for warning in verilator_waivers]

    if simulator == 'verilator':
        compile_cmd = [
            verilator, '--binary', '--timing', '--assert',
            *MODEL_WARNINGS, '-Wno-WIDTH', *waivers, '--timescale-override', timescale,
            '--build-jobs', str(verilator_jobs()), *compiler_flags(),
            *verilator_design, '-o', 'simulate', *source_paths,
        ]
        model = model_directory(Path(model_root or out), top, compile_cmd)
        compile_cmd += ['--Mdir', str(model)]
        return [('compile', compile_cmd), ('simulate', [str(model / 'simulate'), *formatted_plusargs])], model

    stages = []
    if preflight_params and parameters:
        # Xsim and Questa can accept overrides that Verilator rejects (such as
        # localparams), so Verilator lint enforces the same parameter contract first.
        stages.append(('preflight', [
            verilator, '--lint-only', '--timing', '--assert',
            *MODEL_WARNINGS, '-Wno-WIDTH', *waivers, '--timescale-override', timescale,
            *verilator_design, *source_paths,
        ]))

    if simulator == 'xsim':
        compile_cmd = [
            tool('XVLOG', 'xvlog', environ=environ), '-sv',
            *[arg for directory in all_includes for arg in ('-i', directory)],
            *[arg for item in plain_defines for arg in ('-d', item)],
            *source_paths,
        ]
        elaborate_cmd = [
            tool('XELAB', 'xelab', environ=environ), '-debug', 'typical', '--timescale', timescale,
            top, '-s', f'{top}_snapshot',
            *[arg for key, value in sorted(parameters.items()) for arg in ('-generic_top', f'{key}={value}')],
        ]
        simulate_cmd = [
            tool('XSIM', 'xsim', environ=environ), f'{top}_snapshot', '-gui' if gui else '-R',
            *[arg for item in formatted_plusargs for arg in ('-testplusarg', item[1:])],
        ]
        stages += [('compile', compile_cmd), ('elaborate', elaborate_cmd), ('simulate', simulate_cmd)]
        return stages, None

    vlib = tool('VLIB', 'vlib', environ=environ, bin_env='QUESTA_BIN')
    vlog = tool('VLOG', 'vlog', environ=environ, bin_env='QUESTA_BIN')
    vsim = tool('VSIM', 'vsim', environ=environ, bin_env='QUESTA_BIN')
    resolution = timescale.split('/', 1)[1] if '/' in timescale else '1ps'
    compile_cmd = [
        vlog, '-sv', '-mfcu', '-work', 'work', '-timescale', timescale,
        *[f'+incdir+{directory}' for directory in all_includes],
        *[f'+define+{item}' for item in plain_defines],
        *source_paths,
    ]
    simulate_cmd = [
        vsim, '-t', resolution,
        *(('-gui', '-voptargs=+acc') if gui else ('-c', '-onfinish', 'exit', '-do', 'onbreak {quit -f}; run -all; quit -f')),
        *[f'-g/{top}/{key}={value}' for key, value in sorted(parameters.items())],
        *formatted_plusargs,
        f'work.{top}',
    ]
    stages += [('library', [vlib, 'work']), ('compile', compile_cmd), ('simulate', simulate_cmd)]
    return stages, None
