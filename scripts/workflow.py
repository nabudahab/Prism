#!/usr/bin/env python3
"""Run one Prism verb on one manifest: make <verb> [<manifest>] [VARIABLE=value].

VERBS and VARIABLES are the command interface. The Makefile forwards its goals
here and Make supplies command-line assignments through MAKEFLAGS; a direct
invocation takes the same VARIABLE=value words. `make help` prints the tables,
and each verb accepts only its listed manifest kinds and variables. Hardware
comes from manifests; variables choose workloads, limits, host tools and
devices, and output locations.
"""
from contextlib import nullcontext, redirect_stdout
from dataclasses import dataclass
from datetime import datetime, timezone
import fcntl
from functools import partial
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts.build.artifacts import output_path, skip_line
from scripts.build.platforms import platform_defaults, platform_part
from scripts.build.implementation import DEFAULT_EFFORT, DEFAULT_GOAL, EFFORTS, GOALS
from scripts.build import simulators, toolchains


@dataclass(frozen=True)
class Verb:
    kinds: tuple  # accepted manifest kinds; empty takes no manifest
    variables: tuple
    summary: str
    required: tuple = ()


def _path(value):
    path = Path(value).expanduser()
    if not path.is_file():
        raise ValueError(f'file does not exist: {value}')
    return path.resolve()


def _bench(value):
    path = Path(value)
    if path.suffix in ('', '.sv') and path.parent == Path('.') and not path.is_file():
        return path
    return _path(value)


def _positive(value):
    if not value.isdigit() or int(value) < 1:
        raise ValueError(f'expected a positive integer, got {value!r}')
    return int(value)


def _flag(value):
    if value not in ('0', '1'):
        raise ValueError(f'expected 0 or 1, got {value!r}')
    return value == '1'


def _text(value):
    if not value:
        raise ValueError('expected a nonempty value')
    return value


def _choice(*choices):
    def check(value):
        if value not in choices:
            raise ValueError('expected one of ' + ', '.join(choices))
        return value
    return check


def _threads(value):
    threads = _positive(value)
    if threads > 8:
        raise ValueError('expected 1..8 host threads')
    return threads


# name: (meaning shown by help, value check and conversion)
VARIABLES = {
    'BENCH': ('bench name, SV file or bench-description TOML', _bench),
    'CASE': ('one applicable case by name, including expanded names, or one check of prove', _text),
    'COVERS': ('part of a SoC to check, named by a covers tag', _text),
    'PROGRAM': ('workload source: RAM-linked C or RAM-linked assembly', _path),
    'IMAGE': ('prepared test image instead of PROGRAM', _path),
    'APP': ('built application ELF; upload also accepts a binary', _path),
    'EXPECT': ('UART text that completes APP simulation', _text),
    'BOUNDARY': ('hardware boundary: core, tile, cpu or soc (see the boundary table)', _text),
    'PLATFORM': ('required for SoC manifests. Names the directory under source/platform that supplies the FPGA part', _text),
    'NETLIST': ('gls netlist: functional, routed or timing', _choice('functional', 'routed', 'timing')),
    'CYCLES': ('fixed gls comparison window in CPU cycles', _positive),
    'MAX_CYCLES': ('failure timeout in CPU cycles', _positive),
    'MAX_INSTRUCTIONS': ('reference instruction limit', _positive),
    'PROFILE': ('1 measures hart 0 stall causes', _flag),
    'CACHE_OPT': ('1 requests offline cache statistics with PROFILE=1', _flag),
    'PROFILE_TRACE': ('maximum cycles to capture in a performance trace', _positive),
    'TIMEOUT_MS': ('simulated APP timeout in ms; default 100', _positive),
    'SIMULATOR': (f'{", ".join(simulators.NAMES)}; default {simulators.DEFAULT}', _choice(*simulators.NAMES)),
    'GUI': ('1 opens the Xsim or Questa waveform viewer', _flag),
    'THREADS': ('host worker threads for Vivado, Quartus, Placebo or nextpnr-xilinx, 1..8; default 4', _threads),
    'JOBS': ('parallel C++ compile jobs per Verilator model, or parallel checks of prove; default: CPUs available',
             _positive),
    'GOAL': (f'synthesis goal: {", ".join(GOALS)}; default {DEFAULT_GOAL}', _choice(*GOALS)),
    'EFFORT': (f'place-and-route effort: {", ".join(EFFORTS)}; default {DEFAULT_EFFORT}', _choice(*EFFORTS)),
    'INSTANCE': ('system SoC instance for sdk, or SoC instance or UART bridge to upload to', _text),
    'PORT': ('serial device of the boot service UART', _text),
    'MONITOR': ('1 prints application UART output after upload', _flag),
    'RESTART': ('1 restarts retained applications through a UART bridge', _flag),
    'TOOLCHAIN': (f'FPGA toolchain: {", ".join(toolchains.NAMES)}; default from platform manifest',
                  _choice(*toolchains.NAMES)),
    'PROGRAMMER': (f'bitstream loader: {", ".join(toolchains.PROGRAMMERS)}; default from platform manifest',
                   _choice(*toolchains.PROGRAMMERS)),
    'HW_TARGET': ('JTAG target filter for PROGRAMMER=vivado; default *', _text),
    'HW_SERVER': ('Vivado hardware server for PROGRAMMER=vivado; default localhost:3121', _text),
    'CABLE': ('connected cable to use with PROGRAMMER=quartus; default: tool choice', _text),
    'BITSTREAM': ('explicit bitstream; skips descriptor matching', _path),
    'OUTPUT': ('relocated output directory; repeat it on consuming verbs',
               lambda value: output_path(Path(_text(value)).expanduser())),
    'OUTPUT_DIR': ('application directory that sdk creates or refreshes', lambda value: Path(_text(value)).expanduser()),
    'ARGS': ('leaf-script options for directed sim runs or benchmark', shlex.split),
}

# Host tool selections that Make exports to every command; accepted on any verb.
ENVIRONMENT = {'CROSS_COMPILE', 'CXX', 'VERILATOR', 'VIVADO', 'XVLOG', 'XELAB', 'XSIM', 'SPIKE_ROOT', 'SPIKE_LIB',
               'GENERATE', 'PIO', 'PRISM_VERIFY_ROOT', 'PRISM_VERIFY_KEEP_MODELS', 'PRISM_VERIFY_BUDGET_MIB',
               'PLACEBO', 'PLACEBO_GRAPH', 'PLACEBO_DB_ROOT', 'PLACEBO_FRONTEND', 'PLACEBO_YOSYS', 'OPENFPGALOADER',
               'YOSYS', 'NEXTPNR_XILINX', 'OPENXC7_CHIPDB', 'OPENXC7_DB_ROOT', 'FASM2FRAMES', 'XC7FRAMES2BIT',
               'QUARTUS_ROOTDIR', 'QUARTUS_SH', 'QUARTUS_PGM', 'QUESTA_BIN', 'VLIB', 'VLOG', 'VSIM',
               'RISCV_FORMAL', 'SBY'}

VERBS = {
    'help': Verb((), (), 'Show verbs, variables and hardware boundaries'),
    'check': Verb(('soc', 'system'), ('TOOLCHAIN', 'OUTPUT'), 'Validate a configuration and prepare generated inputs'),
    'lint': Verb(('soc', 'system'), ('BENCH',), 'Elaborate connected RTL with Verilator'),
    'sim': Verb(('component', 'soc', 'system'),
                ('BENCH', 'CASE', 'COVERS', 'PROGRAM', 'IMAGE', 'APP', 'EXPECT', 'TIMEOUT_MS', 'PROFILE', 'CACHE_OPT', 'PROFILE_TRACE',
                 'MAX_CYCLES', 'MAX_INSTRUCTIONS', 'SIMULATOR', 'GUI', 'JOBS', 'OUTPUT', 'ARGS'),
                'Run the manifest suite, selected benches or programs, or a ROM-loaded application'),
    'prove': Verb(('component',), ('CASE', 'JOBS', 'OUTPUT'),
                  "Prove a core's instructions for every program within a cycle bound"),
    'benchmark': Verb(('soc',), ('PROGRAM', 'MAX_CYCLES', 'MAX_INSTRUCTIONS', 'JOBS', 'OUTPUT', 'ARGS',
                                   'PROFILE', 'CACHE_OPT', 'PROFILE_TRACE'),
                      'Measure C workloads'),
    'synth': Verb(('soc', 'system'), ('BOUNDARY', 'PLATFORM', 'TOOLCHAIN', 'GOAL', 'THREADS', 'OUTPUT'),
                  'Netlist, utilization and timing estimate'),
    'route': Verb(('soc', 'system'), ('BOUNDARY', 'PLATFORM', 'TOOLCHAIN', 'GOAL', 'EFFORT', 'THREADS', 'OUTPUT'),
                  'Placed and routed design with timing'),
    'gls': Verb(('soc',), ('BENCH', 'CASE', 'PROGRAM', 'BOUNDARY', 'PLATFORM', 'NETLIST', 'CYCLES', 'MAX_CYCLES',
                           'TOOLCHAIN', 'GOAL', 'EFFORT', 'THREADS', 'OUTPUT'), 'Compare RTL with a gate-level netlist'),
    'bitstream': Verb(('system',), ('TOOLCHAIN', 'GOAL', 'EFFORT', 'THREADS', 'OUTPUT'),
                      'Timing-checked FPGA image and bitstream.json'),
    'program': Verb(('system',), ('PROGRAMMER', 'HW_TARGET', 'HW_SERVER', 'CABLE', 'BITSTREAM', 'OUTPUT'),
                    'Program the matching bitstream through JTAG'),
    'upload': Verb(('soc', 'system'), ('APP', 'PORT', 'INSTANCE', 'MONITOR', 'RESTART', 'OUTPUT'),
                   'Upload an application to the boot service, or restart bridge applications', required=('PORT',)),
    'sdk': Verb(('soc', 'system'), ('OUTPUT_DIR', 'INSTANCE'), 'Create or refresh a firmware application with its SDK',
                required=('OUTPUT_DIR',)),
    'editor-sv': Verb(('soc',), (), 'Write slang-server settings for this SoC'),
    'clean': Verb((), (), 'Remove generated framework output'),
}

# Hardware boundary per verb: the harness or top each verb uses for it.
BOUNDARIES = {
    'synth': {'core': 'core_synthesis entry point', 'tile': 'tile_synthesis_top',
              'cpu': 'cpu_synthesis_top (tile and fabric)', 'soc': 'synthesis_top'},
    'gls': {'core': 'core_gate_level bench', 'tile': 'tile_synthesis_top_tb', 'soc': 'synthesis_top_tb'},
}
BOUNDARIES['route'] = BOUNDARIES['synth']
# Leaf options whose values the manifest, a bench description or a variable owns.
OWNED_OPTIONS = {'--config', '--soc', '--system', '--isa', '--clock', '--parameter', '--latency', '--latencies',
                 '--ram-latency', '--cpu-mhz', '--part', '--platform', '--target', '--output', '--program',
                 '--image', '--simulator', '--gui', '--top', '--num-harts', '--max-cycles', '--max-instructions',
                 '--threads', '--profile', '--profile-trace', '--cache-opt'}
MAKE_STATE = ('MAKEFLAGS', 'MAKELEVEL', 'MFLAGS', 'MAKEOVERRIDES')


def help_text():
    lines = ['Usage: make <verb> [<manifest>] [VARIABLE=value]', '', 'Verbs:']
    for name, verb in VERBS.items():
        kinds = '/'.join(verb.kinds) if verb.kinds else 'no manifest'
        lines.append(f'  {name:<11} {verb.summary} [{kinds}]')
        if verb.variables:
            lines.append(f'  {"":<11} variables: {" ".join(verb.variables)}')
        if name == 'sim':
            lines += ['              With no BENCH, CASE, COVERS, PROGRAM, IMAGE or APP, run the whole suite.',
                      '              A system suite runs its UART bridge suites and system cases.',
                      "              Run each SoC's suite with its SoC manifest.",
                      '              BENCH runs all applicable cases or the default bench run.',
                      '              CASE runs one case. Add BENCH to resolve a shared name.',
                      "              COVERS runs one part's suite and the SoC cases whose covers list its tag.",
                      "              PROGRAM compares with Spike by default. C uses system_tb; assembly uses the tile's declared program bench.",
                      "              IMAGE runs a prepared image on BENCH. APP runs an ELF through the SoC's boot service."]
        elif name == 'gls':
            lines += ['              With no selector, run the SoC simulation suite on available netlist views.',
                      '              BENCH, CASE and PROGRAM select runs as in sim. Unsupported cases print SKIP.',
                      '              Use NETLIST=routed for a suite that includes a same-cycle core bench.',
                      '              BOUNDARY selects a hardware diagnostic in place of the suite.']
    lines += ['', 'Variables:']
    lines += [f'  {name:<17} {meaning}' for name, (meaning, _) in VARIABLES.items()]
    lines += ['', 'BOUNDARY values (default soc for synth and route; optional for gls):']
    for verb in ('synth', 'gls'):
        label = 'synth/route' if verb == 'synth' else verb
        lines.append(f'  {label}: ' + '; '.join(f'{key} = {value}' for key, value in BOUNDARIES[verb].items()))
    lines += ['', 'Host tools and environment: ' + ' '.join(sorted(ENVIRONMENT)), 'Reference: docs/build-system.md']
    return '\n'.join(lines)


def make_assignments(environ):
    """Return the command-line assignments that Make passed through MAKEFLAGS."""
    if not environ.get('MAKELEVEL'):
        return []
    from scripts.build.artifacts import make_flag_words
    words = make_flag_words(environ.get('MAKEFLAGS', ''))
    if '--' in words:
        words = words[words.index('--') + 1:]
    else:
        words = [word for word in words if '=' in word and not word.startswith('-')]
    return [re.sub(r'\\([\s\S])', r'\1', word).replace('$$', '$') for word in words]


def parse(argv, environ):
    """Return (verb, manifest path or None, {VARIABLE: converted value})."""
    if not argv:
        argv = ['help']
    name, *words = argv
    if name not in VERBS:
        raise ValueError(f'Unknown verb {name!r}; run make help')
    verb = VERBS[name]
    # Direct arguments come last so they override assignments inherited from Make.
    assignments, positional = {}, []
    for word in [*make_assignments(environ), *words]:
        key, separator, value = word.partition('=')
        if separator and key.isidentifier():
            assignments[key] = value
        else:
            positional.append(word)
    if len(positional) > 1:
        raise ValueError(f'{name}: name one manifest file; got ' + ' '.join(positional))
    manifest = Path(positional[0]).expanduser().resolve() if positional else None
    if verb.kinds and manifest is None:
        raise ValueError(f'{name} needs a manifest file: make {name} <manifest>.toml')
    if not verb.kinds and manifest is not None:
        raise ValueError(f'{name} takes no manifest')
    values = {}
    for key, value in assignments.items():
        if key in ENVIRONMENT:
            continue
        if key not in verb.variables:
            accepted = ', '.join(verb.variables) or 'no variables'
            raise ValueError(f'{name} does not accept {key}; it accepts {accepted}')
        try:
            values[key] = VARIABLES[key][1](value)
        except ValueError as error:
            raise ValueError(f'{key}: {error}') from None
    missing = [key for key in verb.required if key not in values]
    if missing:
        raise ValueError(f'{name} needs ' + ', '.join(f'{key}=...' for key in missing))
    if 'ARGS' in values and OWNED_OPTIONS & {word.split('=', 1)[0] for word in values['ARGS']}:
        owned = sorted(OWNED_OPTIONS & {word.split('=', 1)[0] for word in values['ARGS']})
        raise ValueError('ARGS cannot set ' + ', '.join(owned) +
                         '; the manifest, a bench description or a Make variable owns it')
    if name in ('sim', 'benchmark'):
        from scripts.build.performance import validate_options
        validate_options(values.get('PROFILE', False), values.get('PROFILE_TRACE'), values.get('CACHE_OPT', False))
    if name == 'sim':
        validate_sim_options(values)
    return name, manifest, values


def validate_sim_options(values):
    from scripts.build.bench_cases import SV_OPTIONS, reject_options
    if 'COVERS' in values:
        reject_options(values, {'BENCH', 'CASE', 'PROGRAM', 'IMAGE', 'APP'}, 'COVERS', 'Use COVERS on its own')
    modes = values.keys() & {'CASE', 'PROGRAM', 'IMAGE', 'APP'}
    if len(modes) > 1 or ('APP' in modes and 'BENCH' in values):
        raise ValueError('sim: choose APP alone, or use BENCH with at most one of CASE, PROGRAM and IMAGE')
    if 'APP' in modes:
        reject_options(values, SV_OPTIONS, 'APP simulation', 'Use EXPECT and TIMEOUT_MS for APP')
    else:
        reject_options(values, {'EXPECT', 'TIMEOUT_MS', 'PROFILE', 'CACHE_OPT', 'PROFILE_TRACE'},
                       'this mode', 'Set APP to use application simulation options')
    if 'IMAGE' in modes and 'BENCH' not in values:
        raise ValueError('sim: IMAGE needs BENCH to choose a program bench')
    if not modes and 'BENCH' not in values:
        reject_options(values, SV_OPTIONS, 'the manifest suite', 'Use BENCH, CASE or PROGRAM to choose a run')
    if values.get('GUI') and values.get('SIMULATOR') not in simulators.GUI_SUPPORTED:
        raise ValueError('sim: GUI=1 needs SIMULATOR=' + ' or SIMULATOR='.join(simulators.GUI_SUPPORTED))


class Action:
    """One verb invocation: its output directory, lock, run record and child commands."""

    def __init__(self, verb, manifest, values, output, *, layout=None):
        self.verb, self.manifest, self.values, self.output = verb, manifest, values, output
        self.record = {'verb': verb, 'manifest': str(manifest) if manifest else None,
                       'variables': {key: str(value) for key, value in values.items()},
                       'output': str(output), 'commands': [], 'status': 'running',
                       'started_utc': datetime.now(timezone.utc).isoformat()}
        if layout is not None and getattr(layout, 'multitile', False):
            self.record['tiles'] = layout.tile_records
        # Leaf tools see neither Make's assignments nor an outer SoC selection,
        # apart from the validated JOBS that their model builds read.
        self.environment = {key: value for key, value in os.environ.items()
                            if key not in MAKE_STATE and key not in VARIABLES and key != 'CONFIG'}
        if 'JOBS' in values:
            self.environment['JOBS'] = str(values['JOBS'])

    def __enter__(self):
        # One action at a time per output directory; the lock sits beside it so
        # a leaf that binds the directory to the artifact store can replace it.
        self.output.parent.mkdir(parents=True, exist_ok=True)
        self.lock = (self.output.parent / f'.{self.output.name}.lock').open('w')
        try:
            fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            self.lock.close()
            # Only a verb that accepts OUTPUT can run beside the action holding this directory.
            advice = 'wait for it or set OUTPUT' if 'OUTPUT' in VERBS[self.verb].variables else 'wait for it'
            raise ValueError(f'Another action is using {self.output}; {advice}') from None
        # A link from another verification store is rebound when the run binds its output.
        if not self.output.is_symlink():
            self.output.mkdir(parents=True, exist_ok=True)
        print(f'Output: {self.output}', flush=True)
        return self

    def __exit__(self, kind, error, traceback):
        self.record['status'] = ('passed' if kind is None else
                                 'interrupted' if issubclass(kind, KeyboardInterrupt) else 'failed')
        if error is not None:
            self.record['error'] = str(error)
        self.record['finished_utc'] = datetime.now(timezone.utc).isoformat()
        self.output.mkdir(parents=True, exist_ok=True)
        (self.output / 'run.json').write_text(json.dumps(self.record, default=str, indent=2) + '\n')
        self.lock.close()
        return False

    def run(self, command, *, cwd=ROOT, config=None, env=None, log=None):
        """Run a child tool; config selects the SoC for leaf scripts that read CONFIG.

        With log, the tool's output is also written there, a failure is
        returned rather than raised, and the result is (returncode, output).
        """
        command = list(map(str, command))
        environment = dict(env if env is not None else self.environment)
        if env is None:
            # Children of a verification session reuse its lock and temporary directory.
            environment.update({key: os.environ[key] for key in ('PRISM_VERIFY_SESSION', 'TMPDIR')
                                if key in os.environ})
        if config is not None:
            environment['CONFIG'] = str(config)
        if log is not None:
            from scripts.build.implementation import run_logged
            return run_logged(command, cwd, log, echo=True, record=self.record['commands'], env=environment)
        self.record['commands'].append({'argv': command, 'cwd': str(cwd)})
        print('Running:', shlex.join(command), flush=True)
        subprocess.run(command, cwd=cwd, env=environment, check=True)

    def python(self, script, *arguments, **options):
        self.run([sys.executable, ROOT / script, *arguments], **options)


def soc_layout(manifest, build_root=None, *, single_tile=False):
    from scripts.build.layout import Layout
    layout = Layout(manifest, build_root=build_root)
    if single_tile and getattr(layout, 'multitile', False):
        fabric = (layout.config_root / layout.config['fabric']).resolve()
        count = layout.config['num_tiles']
        raise ValueError(f'{layout.config_path}: BOUNDARY=core or tile needs one tile on a fabric '
                         f'without integration.tile_array; fabric {fabric} declares it, so this {count}-tile SoC '
                         'is a tile array. Set fabric in your SoC manifest to a fabric without '
                         'integration.tile_array and keep one tile; check, lint, sim, benchmark, and synth, route '
                         'or gls with BOUNDARY=soc (or BOUNDARY=cpu for synth and route) accept a tile array')
    return layout


def system_output(name, manifest):
    """Deterministic output for one system manifest; same-named manifests stay separate."""
    return ROOT / 'build/systems' / f'{name}-{hashlib.sha256(str(manifest).encode()).hexdigest()[:10]}'


def soc_output(layout, verb, values, *parts):
    return values.get('OUTPUT') or layout.build_root.joinpath(verb, *parts)


def boundary(verb, values, kind='soc'):
    if 'BOUNDARY' not in values:
        return None if verb == 'gls' else 'soc'
    if kind == 'system':
        raise ValueError(f'{verb}: a system builds its board top; BOUNDARY applies to SoC manifests')
    selected = values['BOUNDARY']
    if selected not in BOUNDARIES[verb]:
        raise ValueError(f'{verb} BOUNDARY must be one of ' + ', '.join(BOUNDARIES[verb]))
    return selected


def _require_matching_toolchain(verb, platform, toolchain, default_toolchain):
    if (toolchain == 'quartus') != (default_toolchain == 'quartus'):
        raise ValueError(f'{verb}: TOOLCHAIN={toolchain} does not match platform {platform} '
                         f'(default toolchain: {default_toolchain})')


# Verb handlers. Each receives the verb, manifest and validated variables.

def check(verb, manifest, kind, values):
    # check takes the output lock that builds hold, without replacing their run.json.
    from scripts.build.implementation import directory_lock
    if kind == 'soc':
        if 'TOOLCHAIN' in values:
            raise ValueError('check: TOOLCHAIN applies to system manifests, whose board it checks')
        output = values.get('OUTPUT')
        with directory_lock(output) if output else nullcontext():
            layout = soc_layout(manifest, output)
            if layout.boot_service is not None:
                from scripts.build.software import boot_service
                boot_service(layout)
        print(f'PASS check: {layout.config_path}')
        print(f'Generated inputs: {layout.generated}')
        return
    from scripts.build.system import SystemLayout, load_system
    from scripts.build.system_platform import board_design
    name, specification, board, _ = load_system(manifest)
    default_toolchain = platform_defaults(board.platform)['toolchain']
    toolchain = values.get('TOOLCHAIN', default_toolchain)
    _require_matching_toolchain(verb, board.platform, toolchain, default_toolchain)
    output = values.get('OUTPUT') or system_output(name, manifest)
    with directory_lock(output):
        selected = SystemLayout(specification, output=output, synthesis=True, board=board)
        tool = toolchains.load(toolchain, output=output, threads=4, run=None)
        design = board_design(selected, board)
        tool.check(design)
        tool.write(design, 'synth', DEFAULT_GOAL)
        for merged, kept in specification.merged_clocks:
            print(f'Clocks: {merged} and {kept} have one rate and share the {kept} domain')
        print(f'PASS check: {manifest}')
        print(f'Generated inputs: {selected.generated}')


def lint(verb, manifest, kind, values):
    if kind == 'soc':
        from scripts.build.lint import lint as lint_soc
        layout = soc_layout(manifest)
        source, top, parameters = 'synthesis_top.sv', None, {}
        if 'BENCH' in values:
            from scripts.build.objects import bench
            selector = values['BENCH']
            if not selector.suffix:
                selector = selector.with_suffix('.sv')
            selected = bench(selector, layout)
            source, top, parameters = selected.source, selected.top, selected.parameters
        with Action(verb, manifest, values, layout.build_root / 'lint', layout=layout) as action:
            action.record['command'] = lint_soc(layout, source, top, run=action.run, parameters=parameters)
        return
    if 'BENCH' in values:
        raise ValueError('lint: a system owns its top; BENCH applies to SoC manifests')
    from scripts.build.system import SystemLayout, load_system
    name, specification, board, _ = load_system(manifest)
    output = system_output(name, manifest)
    with Action(verb, manifest, values, output / 'lint') as action:
        selected = SystemLayout(specification, output=output, board=board)
        # Warnings are fatal, with the width waiver and core waivers that system simulation applies.
        waivers = sorted({warning for layout in selected.layouts.values()
                          for warning in layout.core.get('lint_waivers', [])})
        action.run([os.environ.get('VERILATOR', 'verilator'), '--lint-only', '--timing', '-Wno-WIDTH',
                    *['-Wno-' + warning for warning in waivers], '--top-module', 'prism_system',
                    *selected.verilator_flags(), *selected.sources])


def sim(verb, manifest, kind, values):
    from scripts.build import bench_cases, component_tests
    from scripts.build.artifacts import session
    from scripts.build.objects import simulation_bench

    if kind != 'soc' and values.keys() & {'COVERS', 'PROGRAM', 'IMAGE', 'APP'}:
        raise ValueError('sim: COVERS, PROGRAM, IMAGE and APP use a SoC manifest. Use BENCH or CASE for this manifest')
    if not values.keys() & {'BENCH', 'CASE', 'PROGRAM', 'IMAGE', 'APP'}:
        sim_suite(verb, manifest, kind, values)
        return
    if 'APP' in values:
        sim_app(verb, manifest, values)
        return

    if kind == 'system':
        from scripts.build import system_tests
        from scripts.build.system import load_system
        name, _, _, _ = load_system(manifest)
        output = values.get('OUTPUT') or system_output(name, manifest) / 'sim' / 'selection'
        with Action(verb, manifest, values, output) as action, session([output]):
            system_tests.run_selection(manifest, output, action, values)
        return

    layout = soc_layout(manifest) if kind == 'soc' else None
    selector = values.get('BENCH')
    case_name = values.get('CASE')
    if layout is not None:
        output = soc_output(layout, verb, values, 'selection')
        if 'PROGRAM' in values or 'IMAGE' in values:
            sim_program(verb, manifest, layout, values)
            return
    else:
        output = values.get('OUTPUT') or component_output(manifest) / 'selection'

    with Action(verb, manifest, values, output, layout=layout) as action, session([output]):
        # A TOML bench description selects the source and can supply parameters.
        description = None
        if selector is not None and selector.suffix == '.toml':
            description = simulation_bench(selector, layout)
            selector = description.source
        if layout is None:
            targets = list(component_tests.component_targets(manifest, output, description=description))
        else:
            targets = list(component_tests.soc_targets(layout, description=description))
            if selector is not None and not any(bench_cases.matches_bench(target, selector) for target in targets):
                selected = description or simulation_bench(selector, layout)
                targets.append(bench_cases.layout_target(selected, layout))
                selector = selected.source
        target = bench_cases.find_target(targets, selector, case_name)
        target.run(output / target.name, action, values, case_name)


def sim_program(verb, manifest, layout, values):
    from scripts.build import bench_cases
    from scripts.build.artifacts import session
    from scripts.build.objects import simulation_bench

    selector = values.get('BENCH')
    program = values.get('PROGRAM')
    selected = (bench_cases.default_program_bench(layout, program) if selector is None else
                simulation_bench(selector, layout))
    if program is not None:
        case = bench_cases.ad_hoc_program(selected, program, values)
        output = soc_output(layout, verb, values, selected.top, program.stem)
    else:
        output = soc_output(layout, verb, values, selected.top, 'image')
    with Action(verb, manifest, values, output, layout=layout) as action, session([output]):
        if program is not None:
            bench_cases.run_records(selected, [case], layout, output, action, values)
        else:
            bench_cases.run_default(selected, layout, output, action, values)


def sim_app(verb, manifest, values):
    from scripts.sim_app import simulate
    layout = soc_layout(manifest)
    output = soc_output(layout, verb, values, 'app', values['APP'].stem)
    with Action(verb, manifest, values, output) as action:
        action.record['application_simulation'] = simulate(
            layout, values['APP'], output, expect=values.get('EXPECT'),
            timeout_ms=values.get('TIMEOUT_MS', 100), record=action.record,
            profile=values.get('PROFILE', False), profile_trace=values.get('PROFILE_TRACE'),
            cache_opt=values.get('CACHE_OPT', False))


def prove(verb, manifest, kind, values):
    from scripts.build import proof
    # sim binds the component's directory to its artifact store, so proofs live outside it.
    output = values.get('OUTPUT') or ROOT / 'build/proofs' / component_output(manifest).name
    with Action(verb, manifest, values, output):
        proof.run(manifest, output, values.get('CASE'), values.get('JOBS'))


def benchmark(verb, manifest, kind, values):
    """Pass workload and limits to the benchmark dispatcher."""
    layout = soc_layout(manifest)
    if getattr(layout, 'external_memory', False):
        raise ValueError(f'{layout.config_path}: benchmark requires on-chip RAM; '
                         'this SoC uses external memory (use make sim with APP= to run applications on external memory)')
    output = soc_output(layout, verb, values)
    with Action(verb, manifest, values, output, layout=layout) as action:
        arguments = ['--output', output,
                     '--max-cycles', values.get('MAX_CYCLES', 5_000_000),
                     '--max-instructions', values.get('MAX_INSTRUCTIONS', 5_000_000)]
        if 'PROGRAM' in values:
            arguments += ['--program', values['PROGRAM']]
        if values.get('PROFILE'):
            arguments.append('--profile')
        if values.get('CACHE_OPT'):
            arguments.append('--cache-opt')
        if 'PROFILE_TRACE' in values:
            arguments += ['--profile-trace', values['PROFILE_TRACE']]
        action.python('verification/benchmark.py', *arguments, *values.get('ARGS', []), config=manifest)


def synthesize(verb, manifest, kind, values):
    """synth or route for a SoC hierarchy; route reuses an unchanged make synth netlist and attempts.

    Without OUTPUT, Vivado synthesis lives in synth/<boundary> and route writes
    route/<boundary>/implementation; Quartus writes synth/<boundary>/quartus
    and route/<boundary>/quartus/implementation. OUTPUT holds both, with
    implementation/ inside it.
    """
    if kind == 'system':
        return build_system(verb, manifest, kind, values)
    from scripts.build import implementation
    explicit_toolchain = values.get('TOOLCHAIN')
    if explicit_toolchain in ('vivado-placebo', 'openxc7'):
        raise ValueError(f'{verb}: TOOLCHAIN={explicit_toolchain} builds a system manifest; a SoC {verb} uses '
                         + ('TOOLCHAIN=quartus, vivado or placebo' if verb == 'synth'
                            else 'TOOLCHAIN=vivado or TOOLCHAIN=quartus'))
    info = platform_defaults(values.get('PLATFORM'))
    part = info['part']
    toolchain = explicit_toolchain or info['toolchain']
    if toolchain == 'placebo' and verb != 'synth':
        raise ValueError(f'{verb}: TOOLCHAIN={toolchain} does not support SoC {verb}; '
                         f'a SoC {verb} uses TOOLCHAIN=vivado or TOOLCHAIN=quartus')
    _require_matching_toolchain(verb, values.get('PLATFORM'), toolchain, info['toolchain'])
    selected = boundary(verb, values)
    layout = soc_layout(manifest, single_tile=selected in ('core', 'tile'))
    layout.synthesis_top(selected)
    if toolchain == 'quartus':
        from scripts.build.toolchains.quartus import SYNTHESIS_REPORT, soc_route, soc_synthesis
        output = values.get('OUTPUT') or layout.build_root / verb / selected / 'quartus'
        synthesis = values.get('OUTPUT') or layout.build_root / 'synth' / selected / 'quartus'
        shared = nullcontext() if synthesis == output else implementation.directory_lock(synthesis)
        with Action(verb, manifest, values, output, layout=layout) as action, shared:
            def run(command, cwd, log):
                return action.run(command, cwd=cwd, config=manifest, log=log)
            record = soc_synthesis(layout, selected, synthesis, part=part, family=info['family'],
                                   architecture=info['architecture'], cpu_mhz=layout.target_clock_mhz,
                                   threads=values.get('THREADS', 4), goal=values.get('GOAL', DEFAULT_GOAL), run=run)
            if verb == 'synth':
                print(f'{verb}: {synthesis / SYNTHESIS_REPORT}')
                return
            directory = output / 'implementation'
            soc_route(synthesis, directory, synthesis_key=record['key'],
                      threads=values.get('THREADS', 4), effort=values.get('EFFORT', DEFAULT_EFFORT),
                      run=run)
            print((directory / 'summary.txt').read_text(), end='')
        return
    if toolchain == 'placebo':
        from scripts.build.toolchains.placebo import soc_synthesis
        output = values.get('OUTPUT') or layout.build_root / 'synth' / selected / 'placebo'
        with Action(verb, manifest, values, output, layout=layout) as action:
            def run(command, cwd, log):
                return action.run(command, cwd=cwd, config=manifest, log=log)
            soc_synthesis(layout, selected, output, part=part, architecture=info['architecture'],
                          goal=values.get('GOAL', DEFAULT_GOAL), run=run)
            print(f'{verb}: {output / "post_synth.v"}')
        return
    output = soc_output(layout, verb, values, selected)
    synthesis = values.get('OUTPUT') or layout.build_root / 'synth' / selected
    vivado = os.environ.get('VIVADO', 'vivado')
    shared = nullcontext() if synthesis == output else implementation.directory_lock(synthesis)
    with Action(verb, manifest, values, output, layout=layout) as action, shared:
        def run(command, cwd, log):
            return action.run(command, cwd=cwd, config=manifest, log=log)
        record = implementation.soc_synthesis(
            layout, selected, synthesis, part=part, architecture=info['architecture'],
            cpu_mhz=layout.target_clock_mhz, threads=values.get('THREADS', 4),
            goal=values.get('GOAL', DEFAULT_GOAL), run=run, vivado=vivado)
        if record['audit_failure']:
            raise RuntimeError(f'Synthesis audit failed: {record["audit_failure"]}')
        if verb == 'route':
            checkpoint = synthesis / 'post_synth.dcp'
            script = ROOT / 'scripts/vivado/implement_checkpoint.tcl'

            def command(target, strategy):
                return [vivado, '-mode', 'batch', '-notrace', '-log', 'vivado.log', '-journal', 'vivado.jou',
                        '-source', script, '-tclargs', checkpoint, target, values.get('THREADS', 4), strategy]
            directory = output / 'implementation'
            implementation.implement(
                directory, values.get('EFFORT', DEFAULT_EFFORT), 'internal', command, run=run,
                inputs=[checkpoint, script, ROOT / 'scripts/vivado/strategy_steps.tcl'],
                settings={'synthesis': record['key'], 'tool': implementation.vivado_identity(vivado),
                          'resume_routed': os.environ.get('PRISM_RESUME_ROUTED')})
            print((directory / 'summary.txt').read_text(), end='')


def gls(verb, manifest, kind, values):
    from scripts import gate_level
    info = platform_defaults(values['PLATFORM']) if 'PLATFORM' in values else None
    toolchain = values.get('TOOLCHAIN') or (info['toolchain'] if info else toolchains.DEFAULT)
    if toolchain not in ('vivado', 'quartus'):
        raise ValueError(f'gls: TOOLCHAIN={toolchain} writes no gate-level netlist; '
                         'gls uses TOOLCHAIN=vivado or TOOLCHAIN=quartus')
    if info is not None and (toolchain == 'quartus') != (info['toolchain'] == 'quartus'):
        raise ValueError(f'gls: TOOLCHAIN={toolchain} does not match platform {values["PLATFORM"]} '
                         f'(default toolchain: {info["toolchain"]})')
    netlist = values.get('NETLIST', 'routed' if toolchain == 'quartus' else 'timing')
    if toolchain == 'quartus' and netlist == 'timing':
        raise ValueError('gls: TOOLCHAIN=quartus exports functional post-synthesis and post-route netlists without SDF; '
                         'use NETLIST=routed or NETLIST=functional')
    selected = boundary(verb, values)
    layout = soc_layout(manifest, single_tile=selected in ('core', 'tile'))
    if info is None:
        info = platform_defaults(values.get('PLATFORM'))
    part = info['part']
    if 'CASE' in values and 'PROGRAM' in values:
        raise ValueError('gls: choose CASE or PROGRAM')
    if selected is not None and values.keys() & {'BENCH', 'CASE'}:
        raise ValueError('gls: choose BOUNDARY or use BENCH and CASE to select simulation records')
    output = soc_output(layout, verb, values)
    if toolchain == 'quartus' and 'OUTPUT' not in values:
        output = output / 'quartus'
    with Action(verb, manifest, values, output, layout=layout) as action:
        os.environ['CONFIG'] = str(manifest)
        reports = gate_level.run(layout, selected, output, mode=netlist, cpu_mhz=layout.target_clock_mhz,
                                 part=part, threads=values.get('THREADS', 4),
                                 goal=values.get('GOAL', DEFAULT_GOAL), effort=values.get('EFFORT', DEFAULT_EFFORT),
                                 cycles=values.get('CYCLES'), max_cycles=values.get('MAX_CYCLES'),
                                 program=values.get('PROGRAM'), bench=values.get('BENCH'),
                                 case_name=values.get('CASE'), toolchain=toolchain, family=info['family'],
                                 architecture=info['architecture'])
        action.record['reports'] = [{key: report[key] for key in ('scope', 'bench', 'case', 'mode',
                                                                  'cpu_mhz', 'status', 'reason') if key in report}
                                    for report in reports]
        failed = [gate_level.report_label(report) for report in reports if report['status'] == 'failed']
        if failed:
            raise RuntimeError('Gate-level comparison failed: ' +
                               ', '.join(f'{label} failed' for label in failed))
        explicit = selected is not None or bool(values.keys() & {'BENCH', 'CASE', 'PROGRAM'})
        if explicit and reports and all(report['status'] == 'skipped' for report in reports):
            reasons = list(dict.fromkeys(report.get('reason', 'skipped') for report in reports))
            raise RuntimeError('Gate-level selection skipped every requested case: ' + '; '.join(reasons))


def build_system(verb, manifest, kind, values):
    """synth, route or bitstream for a system with the TOOLCHAIN backend; bitstream also writes bitstream.json.

    Synthesis writes the backend's directory (board/ for Vivado,
    board/<toolchain>/ otherwise) and is reused while its inputs are
    unchanged. route and bitstream run the same attempts in its
    implementation/ directory and reuse unchanged ones. bitstream writes
    the backend's bitstream_artifact from each passing attempt's routed result
    in strategy order and keeps the first attempt whose export succeeds.
    """
    from scripts.build import implementation
    from scripts.build.system import SystemLayout, load_system
    from scripts.build.system_platform import board_design
    boundary(verb, values, 'system')
    if 'PLATFORM' in values:
        raise ValueError(f'{verb}: PLATFORM applies to SoC manifests. The system board selects its platform')
    name, specification, board, files = load_system(manifest)
    default_toolchain = platform_defaults(board.platform)['toolchain']
    toolchain = values.get('TOOLCHAIN', default_toolchain)
    _require_matching_toolchain(verb, board.platform, toolchain, default_toolchain)
    output = values.get('OUTPUT') or system_output(name, manifest)
    stage = {'synth': 'synth', 'route': 'implement', 'bitstream': 'bitstream'}[verb]
    with Action(verb, manifest, values, output) as action:
        def run(command, cwd, log):
            if verb == 'synth':
                (output / 'bitstream.json').unlink(missing_ok=True)
            return action.run(command, cwd=cwd, log=log)
        tool = toolchains.load(toolchain, output=output,
                               threads=values.get('THREADS', 4), run=run)
        selected = SystemLayout(specification, output=output, synthesis=True, board=board)
        design = board_design(selected, board)
        tool.check(design)
        board_files = tool.write(design, stage, values.get('GOAL', DEFAULT_GOAL))
        if verb != 'synth':
            (output / 'bitstream.json').unlink(missing_ok=True)
        record = tool.synthesize()
        if verb == 'synth':
            print(f'{verb}: {tool.directory / tool.synthesis_checkpoint}')
            return
        implemented = tool.directory / 'implementation'
        image = implemented / tool.bitstream_artifact
        image.unlink(missing_ok=True)
        effort = values.get('EFFORT', DEFAULT_EFFORT)
        kept = implementation.implement(
            implemented, effort, tool.criterion, tool.attempt_command, run=run,
            export=partial(tool.export, image=image) if verb == 'bitstream' else None,
            inputs=tool.attempt_inputs(), settings={'synthesis': record['key'], 'tool': tool.identity()},
            strategies=tool.strategies_path, routed=tool.routed_artifact, names=tool.strategy_names(effort))
        attempts = json.loads((implemented / 'effort.json').read_text())['attempts']

        def logs(status, name):
            return ', '.join(str(Path(attempt['directory']) / name) for attempt in attempts
                             if attempt['status'] == status)
        if kept['status'] == 'export failed':
            raise RuntimeError(f'{verb}: {tool.label} could not write the bitstream of any routed design that meets '
                               f'timing; see {logs("export failed", "bitstream.log")}')
        if kept['status'] == 'misses timing':
            failed = logs('tool failed', 'run.log')
            raise RuntimeError(f'{verb}: timing does not close at the declared clocks with EFFORT={effort}; '
                               f'see {Path(kept["directory"]) / "run.log"}' +
                               (f'. {tool.label} failed in {failed}' if failed else '') + tool.timing_advice(kept))
        artifact = image if verb == 'bitstream' else implemented / tool.routed_artifact
        if not artifact.is_file():
            raise RuntimeError(f'{verb} did not produce {artifact}')
        print(f'{verb}: {artifact}')
        if tool.timing_check != 'setup-hold':
            print(f'Timing check: {tool.timing_check}; see {implemented / "summary.txt"}')
        if verb == 'bitstream':
            descriptor = write_descriptor(manifest, files, selected, board, board_files, artifact, output, tool)
            print(f'Bitstream descriptor: {descriptor}')


def descriptor_inputs(files, selected, board_files):
    """Every file whose content determines the bitstream or its upload targets.

    Framework Python is left out: it reaches the bitstream only through the
    generated files recorded here, so a generator edit that changes no output
    leaves the bitstream current."""
    inputs = [*files, *selected.sources]
    for layout in selected.layouts.values():
        # A tile array compiles generated copies of its slots, so list each slot's own sources too.
        for part in (layout, *getattr(layout, 'tiles', ())):
            inputs += [*part.files, *part.manifests]
    # The board record lists its own inputs; the system record nests each
    # SoC's and UART bridge's inputs.
    provenance = json.loads(board_files['manifest'].read_text())
    inputs += [Path(path) for path in provenance['inputs']]
    system = json.loads((selected.generated / 'manifest.json').read_text())
    for record in [*system['socs'], *system['uart_bridges'].values()]:
        inputs += [Path(path) for path in record['inputs']]
    from scripts.build.software import boot_service
    for name, record in selected.boot_services.items():
        service = boot_service(selected.layouts[name])
        inputs += [Path(record['manifest']), Path(record['metadata']), Path(record['image']),
                   *(Path(service[key]) for key in ('startup', 'source', 'linker', 'runtime')),
                   *map(Path, service['sources']), *map(Path, service['headers'])]
    return sorted({str(path) for path in map(Path.resolve, map(Path, inputs)) if path.suffix != '.py'})


def write_descriptor(manifest, files, selected, board, board_files, bitstream, output, tool):
    """Record what a bitstream was built from and with which toolchain; program and upload re-check it.

    The toolchain identity records large device data, such as a Placebo
    graph, by path, size and time rather than by hash."""
    def digest(path):
        return hashlib.sha256(Path(path).read_bytes()).hexdigest()
    bridges = {}
    for name, record in selected.uart_bridges.items():
        path = selected.generated / name / 'bridge-target.json'
        bridges[name] = {'path': str(path), 'sha256': digest(path), 'targets': list(record['spec'].targets)}
    descriptor = {
        'schema': 'prism_bitstream_v2',
        'manifest': str(manifest),
        'part': platform_part(board.platform),
        'toolchain': {'name': tool.name, 'version': tool.version(), 'identity': tool.identity(),
                      'timing_check': tool.timing_check},
        'bitstream': {'path': str(bitstream), 'sha256': digest(bitstream)},
        'reports': {name: str(bitstream.parent / name) for name in tool.reports},
        'clocks': {source.domain: source.mhz for source in board.clocks},
        'inputs': {path: digest(path) for path in descriptor_inputs(files, selected, board_files)},
        'upload_targets': {name: {'path': record['software_target'], 'sha256': digest(record['software_target'])}
                           for name, record in selected.boot_services.items()},
        'bridges': bridges,
    }
    path = output / 'bitstream.json'
    path.write_text(json.dumps(descriptor, indent=2) + '\n')
    return path


# bitstream.json schemas that program and upload accept; v1 predates the toolchain record.
DESCRIPTOR_SCHEMAS = ('prism_bitstream_v1', 'prism_bitstream_v2')


def matching_descriptor(manifest, output):
    """Return bitstream.json for this manifest after re-hashing every recorded input."""
    from scripts.build.system import load_system
    _, _, board, _ = load_system(manifest)
    path = output / 'bitstream.json'
    if not path.is_file():
        raise ValueError(f'No bitstream for {manifest} in {output}; run make bitstream {manifest}'
                         ' (with the same OUTPUT)')
    descriptor = json.loads(path.read_text())
    if descriptor.get('schema') not in DESCRIPTOR_SCHEMAS:
        raise ValueError(f'{path}: not a ' + ' or '.join(DESCRIPTOR_SCHEMAS) + ' descriptor')
    if descriptor['manifest'] != str(manifest):
        raise ValueError(f'{path} was built from {descriptor["manifest"]}, not {manifest}')
    if descriptor['part'] != platform_part(board.platform):
        raise ValueError(f'{path} targets {descriptor["part"]}; this manifest selects {platform_part(board.platform)}')
    # Programming and upload both require the build inputs and generated targets
    # to match the bitstream descriptor.
    recorded = {**descriptor['inputs'], descriptor['bitstream']['path']: descriptor['bitstream']['sha256'],
                **{record['path']: record['sha256'] for record in descriptor['upload_targets'].values()},
                **{record['path']: record['sha256'] for record in descriptor['bridges'].values()}}
    changed = [name for name, expected in recorded.items()
               if not Path(name).is_file() or hashlib.sha256(Path(name).read_bytes()).hexdigest() != expected]
    if changed:
        shown = ', '.join(changed[:3]) + (f' and {len(changed) - 3} more' if len(changed) > 3 else '')
        raise ValueError(f'The bitstream in {output} is stale; changed or missing since it was built: {shown}. '
                         f'Run make bitstream {manifest}')
    return descriptor


def program(verb, manifest, kind, values):
    """Load the bitstream that bitstream.json matches, or BITSTREAM, with PROGRAMMER."""
    from scripts.build.system import load_system
    name, _, board, _ = load_system(manifest)
    defaults = platform_defaults(board.platform)
    programmer = values.get('PROGRAMMER', defaults['programmer'])
    _, rejected = toolchains.program_command(programmer, '', values)
    misplaced = [key for key in rejected if key in values]
    if misplaced:
        raise ValueError(f'program: {", ".join(misplaced)} selects a device for another programmer; '
                         f'PROGRAMMER={programmer} does not accept it')
    output = values.get('OUTPUT') or system_output(name, manifest)
    if 'BITSTREAM' in values:
        bitstream = values['BITSTREAM']
    else:
        bitstream = Path(matching_descriptor(manifest, output)['bitstream']['path'])
    command, _ = toolchains.program_command(programmer, bitstream, values, part=defaults['part'],
                                            cable=defaults['openfpgaloader_cable'])
    with Action(verb, manifest, values, output / 'program') as action:
        action.run(command, cwd=output / 'program')
        action.record['programmed_bitstream'] = str(bitstream)


def upload_target(descriptor, instance):
    """Return (target JSON, bridge member or None, is bridge) for an INSTANCE selection."""
    bridges = descriptor['bridges']
    members = {member: bridge for bridge, record in bridges.items() for member in record['targets']}
    independent = [name for name in descriptor['upload_targets'] if name not in members]
    choices = [*independent, *bridges]
    if instance is None:
        if len(choices) != 1:
            raise ValueError('upload: set INSTANCE to one of ' + ', '.join(choices or ['(no boot service)']))
        instance = choices[0]
    if instance in bridges:
        return bridges[instance]['path'], None, True
    if instance in members:
        return bridges[members[instance]]['path'], instance, True
    if instance in independent:
        return descriptor['upload_targets'][instance]['path'], None, False
    raise ValueError(f'upload: INSTANCE must be one of {", ".join(choices)}; '
                     'a bridge member also uploads through its bridge')


def upload(verb, manifest, kind, values):
    restart = values.get('RESTART', False)
    if restart and 'APP' in values:
        raise ValueError('upload: RESTART=1 restarts the retained application; remove APP')
    if not restart and 'APP' not in values:
        raise ValueError('upload needs APP=... (or RESTART=1 for a UART bridge)')
    arguments = ['--port', values['PORT']]
    if 'APP' in values:
        arguments += ['--image', values['APP']]
    if values.get('MONITOR'):
        arguments.append('--monitor')
    if kind == 'soc':
        if restart or 'INSTANCE' in values:
            raise ValueError('upload: INSTANCE and RESTART select system targets; this is a SoC manifest')
        from scripts.build.software import boot_service, runtime_profile
        from scripts.software_target import export
        layout = soc_layout(manifest)
        profile = runtime_profile(layout, boot_service(layout)['runtime'])
        output = soc_output(layout, verb, values)
        with Action(verb, manifest, values, output) as action:
            compiler = layout.software_target['compiler']
            export(layout.memory_path, compiler['march'], output / 'target', abi=compiler['abi'],
                   runtime=profile['profile'], selected_layout=layout)
            action.python('scripts/uart_upload.py', *arguments, '--software-target',
                          output / 'target/software-target.json')
        return
    from scripts.build.system import load_system
    name, _, _, _ = load_system(manifest)
    output = values.get('OUTPUT') or system_output(name, manifest)
    target, member, bridge = upload_target(matching_descriptor(manifest, output), values.get('INSTANCE'))
    if restart and not bridge:
        raise ValueError('upload: RESTART=1 applies to UART bridge targets')
    arguments += ['--target', target]
    if member is not None:
        arguments += ['--instances', member]
    if restart:
        arguments.append('--restart')
    with Action(verb, manifest, values, output / 'upload') as action:
        action.python('scripts/uart_upload.py', *arguments)


def component_output(manifest):
    return ROOT / 'build/components' / (
        f'{manifest.parent.name}-{hashlib.sha256(str(manifest).encode()).hexdigest()[:10]}')


class SuiteOutput:
    """Forward live framework output and keep complete SKIP lines in emission order."""

    def __init__(self, stream):
        self.stream = stream
        self.partial = ''
        self.skipped = []

    def write(self, text):
        *lines, self.partial = (self.partial + text).split('\n')
        for line in lines:
            skipped = skip_line(line)
            if skipped is not None:
                self.skipped.append(skipped)
        return self.stream.write(text)

    def __getattr__(self, name):
        return getattr(self.stream, name)


def sim_suite(verb, manifest, kind, values):
    from scripts.build import component_tests
    from scripts.build.artifacts import session
    # A system suite generates each SoC's layout in the directory that the SoC's
    # own suite uses, so the store session covers its generation as well as its use.
    with session():
        layout = None
        if kind == 'system':
            from scripts.build import system_tests
            from scripts.build.system import load_system
            name, _, _, _ = load_system(manifest)
            output = values.get('OUTPUT') or system_output(name, manifest) / 'sim' / 'suite'
            run = partial(system_tests.run, manifest, output)
        elif kind == 'component':
            output = values.get('OUTPUT') or component_output(manifest)
            run = partial(component_tests.run_component, manifest, output)
        else:
            layout = soc_layout(manifest, values.get('OUTPUT'))
            output = layout.build_root / 'sim' / 'suite'
            run = partial(component_tests.run_soc, layout, covers=values.get('COVERS'))
        with Action(verb, manifest, values, output, layout=layout) as action:
            report = SuiteOutput(sys.stdout)
            with redirect_stdout(report):
                run(action)
            warnings = len(action.record.get('coverage_warnings', []))
            print(f'Summary: {len(report.skipped)} skipped, {warnings} coverage warnings', flush=True)
            for line in report.skipped:
                print(line, flush=True)
            print(f'PASS sim {manifest}', flush=True)


def sdk(verb, manifest, kind, values):
    from scripts.sdk import create
    create(manifest, values['OUTPUT_DIR'], system=kind == 'system', instance=values.get('INSTANCE'))


def editor_sv(verb, manifest, kind, values):
    from scripts.editor_sv import prepare
    prepare(manifest)


# Firmware projects build with their own tools, so their output is cleaned by
# those tools' rules rather than by matching directory names: scripts/build is
# Python source, and directories outside these projects are never visited.
APPLICATION_PROJECTS = ("examples/*",)
PYTHON_SOURCE_TREES = ("scripts", "verification", "firmware", "tests", "source")


def remove_generated(path):
    """Delete one generated directory inside the checkout; a symlink loses only its link."""
    if path.is_symlink():
        path.unlink()
    elif path.is_dir():
        if ROOT.resolve() not in path.resolve().parents:
            raise ValueError(f"refusing to clean a directory outside the checkout: {path}")
        shutil.rmtree(path)


def clean_platformio(project):
    # PlatformIO writes to .pio/build unless [platformio] relocates it; a
    # relocated directory is reported rather than guessed.
    import configparser
    settings = configparser.ConfigParser(interpolation=None)
    settings.read(project / "platformio.ini")
    if settings.has_section("platformio") and {"build_dir", "workspace_dir"} & set(settings["platformio"]):
        print(f"clean: skipped {project.relative_to(ROOT)}; platformio.ini relocates its build directory")
        return
    remove_generated(project / ".pio" / "build")
    workspace = project / ".pio"
    if workspace.is_dir() and not workspace.is_symlink() and not any(workspace.iterdir()):
        workspace.rmdir()


def clean(*_):
    # Only generated output is removed; sources and vendor IP stay.
    remove_generated(ROOT / "build")
    for pattern in APPLICATION_PROJECTS:
        for project in sorted(ROOT.glob(pattern)):
            if (project / "Makefile").is_file():
                # The project's own clean target removes its build/ and the
                # compile_commands.json written by its prepare step.
                subprocess.run(["make", "--no-print-directory", "-C", str(project), f"PRISM_ROOT={ROOT}", "clean"],
                               check=True)
            if (project / "platformio.ini").is_file():
                clean_platformio(project)
    for tree in PYTHON_SOURCE_TREES:
        for cache in list((ROOT / tree).rglob("__pycache__")):
            remove_generated(cache)


HANDLERS = {'check': check, 'lint': lint, 'sim': sim, 'prove': prove, 'benchmark': benchmark,
            'synth': synthesize, 'route': synthesize, 'gls': gls, 'bitstream': build_system, 'program': program,
            'upload': upload, 'sdk': sdk, 'editor-sv': editor_sv, 'clean': clean}


def dispatch(verb, manifest, values):
    if verb == 'help':
        print(help_text())
        return
    if verb == 'clean':
        clean()
        return
    from scripts.build.objects import design
    kind = design(manifest).kind
    if kind not in VERBS[verb].kinds:
        raise ValueError(f'{verb} takes a {" or ".join(VERBS[verb].kinds)} manifest; {manifest} is a {kind} manifest')
    HANDLERS[verb](verb, manifest, kind, values)


def host_tools(argv):
    """Host tool assignments among direct VARIABLE=value words.

    Make exports its command-line assignments to the environment itself; a
    direct invocation applies them here so child tools see the same selection.
    """
    words = (word.partition('=') for word in argv)
    return {key: value for key, separator, value in words if separator and key in ENVIRONMENT}


def main(argv=None, environ=None):
    environ = os.environ if environ is None else environ
    argv = sys.argv[1:] if argv is None else argv
    try:
        verb, manifest, values = parse(argv, environ)
        os.environ.update(host_tools(argv))
        from scripts.build.artifacts import verification_root
        verification_root()
        # Model builds in this process read the validated JOBS, never an unvalidated one.
        os.environ.pop('JOBS', None)
        if 'JOBS' in values:
            os.environ['JOBS'] = str(values['JOBS'])
        dispatch(verb, manifest, values)
        return 0
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as error:
        print(f'make: {error}', file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
