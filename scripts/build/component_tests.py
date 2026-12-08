"""Run the benches, C examples and runners that component and SoC manifests declare.

A component lists unit_tests (bench module names found in its test_dirs), C
examples and [[test_runners]]. Core and cache benches run in a tile unless
standalone_benches selects them. Standalone benches compile against one entry
point and use the supplied memory map or the case's map. Examples and drivers
compile against the supplied map's register header. Runners receive
PRISM_COMPONENT_MANIFEST and an output directory. The Make sim workflow calls
this module for suite and directed component runs.
"""
from dataclasses import replace
import json
import os
from pathlib import Path
import shutil
import sys

from scripts.build.components import Components, path_list
from scripts.build.memory import generate
from scripts.build import artifacts, manifests
from scripts.build import bench_cases
from scripts.build import generator
from scripts.build import simulators
from scripts.build import vendor
from scripts.build.bench_bindings import require_covered
from scripts.build.objects import simulation_bench

ROOT = Path(__file__).resolve().parents[2]
COMPONENT_FIXTURE = ROOT / 'testbench/soc/component_test.toml'
# Entry points whose benches run inside a selected tile's sources.
TILE_ENTRIES = {'tile', 'core', 'instruction_cache', 'data_cache'}
# RV32I with the CSR and FENCE.I instructions that firmware/include/riscv.h uses.
# "-x c" compiles every input as C; GCC otherwise ignores a file it takes for a linker input.
EXAMPLE_FLAGS = ('-std=c11', '-Wall', '-Wextra', '-Werror', '-march=rv32i_zicsr_zifencei',
                 '-mabi=ilp32', '-ffreestanding', '-c', '-x', 'c')


def _tool(variable, default, suffix=''):
    return lambda: shutil.which(os.environ.get(variable, default) + suffix) is not None


def spike_available():
    """Check the headers and link libraries used by program_io's Spike adapter."""
    if not os.environ.get('SPIKE_ROOT') or not os.environ.get('SPIKE_LIB'):
        return False
    root = Path(os.environ['SPIKE_ROOT'])
    libraries = Path(os.environ['SPIKE_LIB'])
    headers = ('riscv/processor.h', 'riscv/simif.h', 'riscv/mmu.h')
    return (all((root / header).is_file() for header in headers) and
            any((root / config).is_file() for config in ('config.h', 'build/config.h')) and
            all(any((libraries / f'lib{name}{suffix}').is_file() for suffix in ('.a', '.so', '.dylib'))
                for name in ('riscv', 'fesvr', 'softfloat', 'disasm')))


def placebo_available():
    """Check the Placebo executable, its compiled device graph with .nodes index, and its device database."""
    graph, database = os.environ.get('PLACEBO_GRAPH'), os.environ.get('PLACEBO_DB_ROOT')
    return (_tool('PLACEBO', 'placebo')() and bool(graph) and Path(graph).is_file() and
            Path(graph).with_suffix('.nodes').is_file() and bool(database) and Path(database).is_dir())


def openxc7_available():
    """Check Yosys, nextpnr-xilinx, the frame tools, the prjxray-db directory and any chip database override."""
    chipdb, database = os.environ.get('OPENXC7_CHIPDB'), os.environ.get('OPENXC7_DB_ROOT')
    return (all(_tool(variable, default)() for variable, default in (
                ('YOSYS', 'yosys'), ('NEXTPNR_XILINX', 'nextpnr-xilinx'), ('FASM2FRAMES', 'fasm2frames'),
                ('XC7FRAMES2BIT', 'xc7frames2bit'))) and
            (not chipdb or Path(chipdb).is_file()) and bool(database) and Path(database).is_dir())


# name: (available?, optional, how to provide it)
REQUIREMENTS = {
    'verilator': (_tool('VERILATOR', 'verilator'), False, 'install Verilator (docs/getting-started.md)'),
    'riscv-gcc': (_tool('CROSS_COMPILE', 'riscv-none-elf-', 'gcc'), False,
                  'set CROSS_COMPILE to a RISC-V GCC prefix (docs/getting-started.md)'),
    'vivado': (_tool('VIVADO', 'vivado'), True, 'put Vivado on PATH'),
    'questa': (lambda: shutil.which(simulators.tool('VSIM', 'vsim', bin_env='QUESTA_BIN')) is not None,
               True, 'put Questa on PATH or set QUESTA_BIN'),
    'placebo': (placebo_available, True,
                'put placebo on PATH and set PLACEBO_GRAPH and PLACEBO_DB_ROOT (docs/build-system.md)'),
    'openxc7': (openxc7_available, True,
                'put yosys with the slang plugin, nextpnr-xilinx, fasm2frames and xc7frames2bit on PATH and set '
                'OPENXC7_DB_ROOT (docs/build-system.md)'),
    'spike': (spike_available, True,
              'set SPIKE_ROOT and SPIKE_LIB to built Spike headers and libraries (docs/verification.md)'),
}


def missing(requires, label):
    """Return the unavailable optional prerequisites; raise for a missing required tool."""
    absent = []
    for name in requires:
        if name not in REQUIREMENTS:
            raise ValueError(f'{label}: unknown test prerequisite {name!r}; use ' + ', '.join(REQUIREMENTS))
        available, optional, remedy = REQUIREMENTS[name]
        if not available():
            if not optional:
                raise ValueError(f'{label} needs {name}: {remedy}')
            absent.append(f'{name} ({remedy})')
    return absent


def supplied_map():
    return manifests.load_inherited(COMPONENT_FIXTURE, manifests.SOC, manifests.SOC_PATHS)[0]['memory']


def _prepare_bench(manifest, bench, generated, *, entrypoint=None, components=None, memory=None):
    """Resolve sources and write generated headers for a standalone component bench."""
    components = components or Components()
    manifest = Path(manifest).resolve()
    record = components.load(manifest)
    entries = record.get('entrypoints', {})
    if entrypoint is None and len(entries) != 1:
        raise ValueError(f'{manifest}: a standalone bench needs exactly one entry point, '
                         'or one whose top is the bench name without _tb')
    entry = entrypoint if entrypoint is not None else next(iter(entries))
    sources = components.sources(manifest, entry)
    dependencies = entries[entry].get('dependencies', record.get('dependencies', []))
    paths = list(dict.fromkeys([path for dependency in dependencies
                               for path in components.closure(manifest.parent / dependency)] + [manifest]))
    includes = [path.parent / directory for path in paths
                for directory in components.records[path].get('include_dirs', [])]
    generated = Path(generated)
    generated.mkdir(parents=True, exist_ok=True)
    if memory is None:
        memory = supplied_map()
    generate(ROOT, {'memory': str(memory)}, generated,
             components=((path, components.records[path]) for path in paths))
    bench_directory = Path(bench).resolve().parent
    from scripts.build.fabric import configuration
    (generated / 'fabric_config.vh').write_text(
        configuration(record if 'fabric' in entries else {}, manifest))
    from scripts.build.dcache import check_coherent_line, coherence_configuration, configuration as dcache_configuration
    fabric = record if 'fabric' in entries else {}
    coherent_line = None
    for channel, header in (('data', 'dcache_config.vh'), ('instruction', 'icache_config.vh')):
        caches = [path for path in paths if channel + '_cache' in components.records[path].get('entrypoints', {})]
        if len(caches) > 1:
            raise ValueError(f'{manifest}: standalone benches require one {channel}-cache configuration')
        cache_path = caches[0] if caches else manifest
        cache = components.records[cache_path] if caches else {}
        (generated / header).write_text(dcache_configuration(cache, cache_path, channel))
        if channel == 'data':
            coherent_line = check_coherent_line(cache, cache_path, fabric, manifest)
    (generated / 'coherence_config.vh').write_text(coherence_configuration(coherent_line, fabric, manifest))
    return components, record, sources, paths, bench_directory, includes, memory


def compile_bench(manifest, bench, model, *, parameters=None, entrypoint=None, components=None, memory=None):
    """Build a standalone bench against one component entry point.

    The supplied memory map's generated headers come first on the include path,
    so benches can use the map's PRISM_* constants. The caller binds model to
    the artifact store for the compilation and simulation session, and supplies
    entrypoint when the component declares several.
    """
    model = Path(model)
    generated = model / 'generated'
    components, record, sources, paths, bench_directory, includes, memory = _prepare_bench(
        manifest, bench, generated, entrypoint=entrypoint, components=components, memory=memory)
    command = [os.environ.get('VERILATOR', 'verilator'), '--binary', '--timing', '--assert',
               '--timescale-override', '1ns/1ps', '--build-jobs', str(artifacts.verilator_jobs()),
               *artifacts.compiler_flags(), *['-Wno-' + warning for warning in record.get('lint_waivers', [])],
               '--top-module', Path(bench).stem,
               '--Mdir', str(model), '-o', 'simulate', '-I' + str(generated),
               '-I' + str(bench_directory),
               *['-I' + str(path) for path in dict.fromkeys(includes)],
               *[f'-G{name}={value}' for name, value in sorted((parameters or {}).items())],
               *map(str, dict.fromkeys(sources)), str(bench)]
    log = model.parent / f'{model.name}.compile.log'
    inputs = [*sources, *paths, *components.inherited_files, Path(__file__), ROOT / 'scripts/build/fabric.py',
              ROOT / 'scripts/build/dcache.py', ROOT / 'scripts/build/microarchitecture.py', ROOT / 'scripts/build/memory.py',
              ROOT / 'scripts/build/registers.py', Path(memory),
              *[path for path in generated.iterdir() if path.is_file()],
              *sorted(path for path in bench_directory.iterdir()
                      if path.suffix in ('.sv', '.svh', '.vh') and path != Path(bench).resolve())]
    inputs += [path.parent / filename for path in paths
               for filename in components.records[path].get('files', [])
               if (path.parent / filename).is_file()]
    artifacts.compile_model(command, log, inputs=inputs)
    return model / 'simulate'


def find_bench(components, manifest, name):
    directories = [manifest.parent / directory for directory in components.records[manifest].get('test_dirs', [])]
    matches = [directory / f'{name}.sv' for directory in directories if (directory / f'{name}.sv').is_file()]
    if len(matches) != 1:
        raise ValueError(f'{manifest}: unit test {name} needs exactly one {name}.sv in its test_dirs; found {matches}')
    return matches[0]


def run_bench(manifest, name, output, action, components, *, selected=None,
              case_name=None, honor_description=False, simulator=simulators.DEFAULT, gui=False):
    bench = find_bench(components, manifest, name)
    entries = components.records[manifest].get('entrypoints', {})
    entrypoint = None
    if len(entries) > 1:
        matches = [entry for entry, record in entries.items()
                   if entry not in TILE_ENTRIES and record['top'] == name.removesuffix('_tb')]
        if len(matches) != 1:
            raise ValueError(f'{manifest}: {name} needs one matching entry point; found {matches}')
        entrypoint = matches[0]
    selected = selected or simulation_bench(bench, None)
    if selected.memory_latency is not None:
        raise ValueError(f'{selected.manifest}: memory_latency applies to native program benches. '
                         'Use parameters for a standalone component bench')
    if not selected.cases:
        _run_bench(manifest, name, bench, output, action, components,
                   entrypoint=entrypoint, parameters=selected.parameters, simulator=simulator, gui=gui)
        return
    for case in bench_cases.available(selected, None, honor_description=honor_description):
        if case_name not in (None, case['name']):
            continue
        if case.get('when') or case.get('programs') or 'image' in case:
            raise ValueError(f'{selected.manifest}: standalone cases require parameters, plusargs and optional memory only')
        parameters = {**selected.parameters, **case.get('parameters', {})}
        if case.get('case', case['name']):
            parameters['CASE'] = json.dumps(case.get('case', case['name']))
        _run_bench(manifest, name, bench, output / case['name'], action, components,
                   entrypoint=entrypoint, parameters=parameters,
                   plusargs=case.get('plusargs', []), memory=case.get('memory'),
                   timeout=case.get('timeout', 600), model_root=output, simulator=simulator, gui=gui)


def standalone_target(manifest, name, components, *, description=None):
    source = find_bench(components, manifest, name)
    explicit = description is not None and description.source == source
    selected = description if explicit else simulation_bench(source, None)

    def run(output, action, values, case_name=None):
        bench_cases.reject_options(values, bench_cases.SV_OPTIONS - {'SIMULATOR', 'GUI'},
                                   'a standalone component bench',
                                   'Use its bench description for parameters and plusargs')
        simulator = values.get('SIMULATOR', simulators.DEFAULT)
        requirement = {'xsim': 'vivado', 'questa': 'questa'}.get(simulator, simulator)
        absent = missing([requirement], f'sim {manifest}')
        if absent:
            raise ValueError(f'sim {manifest} needs ' + '; '.join(absent))
        run_bench(manifest, name, output, action, components,
                  selected=selected, case_name=case_name, honor_description=explicit,
                  simulator=simulator, gui=values.get('GUI', False))

    names = tuple(case['name'] for case in bench_cases.available(selected, None, honor_description=explicit))
    return bench_cases.BenchTarget(name, source, names, run)


def _run_bench(manifest, name, bench, output, action, components, *, entrypoint=None,
               parameters=None, plusargs=(), memory=None, timeout=600, model_root=None,
               simulator=simulators.DEFAULT, gui=False):
    with artifacts.session() as budget:
        if simulator == 'verilator':
            if model_root is None:
                model_path = output / 'models' / name
            else:
                # Keep case results separate while sharing models with equal elaboration inputs.
                # compile_model also checks the compiler, command and contents of these inputs.
                selected_map = Path(memory or supplied_map()).resolve()
                identity = [manifest, bench, entrypoint or '', selected_map,
                            *(f'{key}={value}' for key, value in sorted((parameters or {}).items()))]
                model_path = artifacts.model_directory(model_root, name, identity)
            model = budget.bind(model_path, generated=True)
            executable = compile_bench(manifest, bench, model, components=components, entrypoint=entrypoint,
                                       parameters=parameters, memory=memory)
            command = [str(executable), *['+' + value.removeprefix('+') for value in plusargs]]
            action.record['commands'].append({'argv': command, 'cwd': str(model)})
            log = output / f'{name}.log'
            artifacts.execute(command, log, cwd=model, timeout=timeout)
            text = log.read_text()
            if 'PASS' not in text:
                raise RuntimeError(f'{name} failed; see {log}')
        else:
            output = Path(output).resolve()
            output.mkdir(parents=True, exist_ok=True)
            if not gui:
                simulators.cleanup(simulator, output)
            _, record, sources, _, bench_directory, includes, _ = _prepare_bench(
                manifest, bench, output / 'generated', entrypoint=entrypoint, components=components, memory=memory)
            stages, _ = simulators.build_stages(
                simulator,
                sources=[*dict.fromkeys(sources), bench],
                include_dirs=[output / 'generated', bench_directory, *includes],
                top=Path(bench).stem,
                parameters=parameters,
                plusargs=plusargs,
                out=output,
                gui=gui,
                verilator_waivers=record.get('lint_waivers', ()),
            )
            text = ''
            for stage, command in stages:
                action.record['commands'].append({'argv': list(map(str, command)), 'cwd': str(output)})
                log = output / (f'{name}.log' if stage == 'simulate' else f'{stage}.log')
                artifacts.execute(command, log, cwd=output, timeout=timeout)
                text = simulators.normalize_log(simulator, log.read_text())
                if simulators.error_seen(text):
                    raise RuntimeError(f'{name} {stage} failed; see {log}')
            if not gui:
                simulators.cleanup(simulator, output)
                if 'PASS' not in text:
                    raise RuntimeError(f'{name} failed; see {output / f"{name}.log"}')
    artifacts.emit_bench_skips(text)
    print(f'PASS {name}', flush=True)


def runner_system_missing(system_manifest):
    from scripts.build.system import load_system
    _, spec, _, _ = load_system(system_manifest)
    return vendor.missing_for_socs(soc.config for soc in spec.socs)


def compile_examples(manifest, record, output, action):
    """Compile each declared C example and driver file, without linking it, against the supplied
    map's register header; a driver header compiles as its own translation unit.

    The examples are checked here, so an unfinished one stops only the runs that compile it."""
    files = [('example', name) for name in path_list(record, 'examples', manifest)]
    files += [('driver', name) for name in path_list(record, 'drivers', manifest)]
    for kind, name in files:
        if not (manifest.parent / name).is_file():
            raise ValueError(f'{manifest}: {kind}s names a missing file: {name}')
    if not files:
        return
    missing(['riscv-gcc'], f'{manifest} examples')
    output = output / 'examples'
    output.mkdir(parents=True, exist_ok=True)
    generate(ROOT, {'memory': supplied_map()}, output, rtl=False)
    for kind, name in files:
        action.run([os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc', *EXAMPLE_FLAGS, '-o',
                    output / 'example.o', '-I', output, '-I', ROOT / 'firmware/include', manifest.parent / name])
        print(f'PASS {kind} {name}', flush=True)


def run_runners(manifest, record, output, action, *, config=None):
    """Compile the declared examples, then run the declared runners with
    PRISM_COMPONENT_MANIFEST. Return skipped descriptions."""
    compile_examples(manifest, record, output, action)
    skipped = []
    for index, runner in enumerate(record.get('test_runners', [])):
        script = (manifest.parent / runner['script']).resolve()
        arguments = list(runner.get('arguments', []))
        system = manifest.parent / runner['system'] if 'system' in runner else None
        if system is not None:
            arguments += ['--system', str(system.resolve())]
        label = ' '.join([Path(runner['script']).name, *arguments])
        absent = missing(runner.get('requires', []), label)
        if system is not None:
            absent.extend(runner_system_missing(system))
        if absent:
            print(f'SKIP {label}: needs ' + '; '.join(absent), flush=True)
            skipped.append(f'{label}: needs ' + '; '.join(absent))
            continue
        command = [sys.executable, script, *arguments, '--output', output / f'runner{index}-{script.stem}']
        # Protect the managed output containing this runner's logs and models.
        anchor = next((path for path in (output, *output.parents) if path.is_symlink()), output)
        with artifacts.session([anchor]):
            action.run(command, env={**action.environment,
                                     **{key: os.environ[key] for key in ('PRISM_VERIFY_SESSION', 'TMPDIR')
                                        if key in os.environ},
                                     'PRISM_COMPONENT_MANIFEST': str(manifest),
                                     'PYTHONPATH': os.pathsep.join((str(ROOT), str(ROOT / 'verification'))),
                                     **({'CONFIG': str(config)} if config is not None else {})})
        print(f'PASS {label}', flush=True)
    return skipped


def validate(manifest, record):
    for key, kind in (('test_tile', 'tile'), ('test_soc', 'SoC')):
        if key in record:
            context = record[key]
            if not isinstance(context, str) or not context or not (manifest.parent / context).is_file():
                raise ValueError(f'{manifest}: {key} must name an existing {kind} manifest')
    if 'test_tile_benches' in record:
        benches = record['test_tile_benches']
        if not isinstance(benches, list) or any(not isinstance(name, str) or not name for name in benches):
            raise ValueError(f'{manifest}: test_tile_benches must list bench names')
    for index, runner in enumerate(record.get('test_runners', [])):
        label = f'{manifest}: test_runners[{index}]'
        if not isinstance(runner.get('script'), str) or not (manifest.parent / runner['script']).is_file():
            raise ValueError(f'{label}.script must name an existing Python runner')
        for field in ('arguments', 'requires'):
            values = runner.get(field, [])
            if not isinstance(values, list) or any(not isinstance(value, str) or not value for value in values):
                raise ValueError(f'{label}.{field} must be a list of nonempty strings')
        if 'system' in runner:
            system = runner['system']
            if not isinstance(system, str) or not system or not (manifest.parent / system).is_file():
                raise ValueError(f'{label}.system must name an existing system manifest')
        for name in runner.get('requires', []):
            if name not in REQUIREMENTS:
                raise ValueError(f'{label}: unknown prerequisite {name!r}; use ' + ', '.join(REQUIREMENTS))


def tile_component_layout(manifest, record, output):
    """Compose the declared tile context with the tested component installed."""
    from scripts.build.layout import Layout
    from scripts.build import tiles
    context = (manifest.parent / record['test_tile']).resolve()
    tile, context_core = tiles.load(context)
    test_core = bool(record.get('entrypoints', {}).keys() & {'core', 'tile'})
    core_path, core_record = (manifest, record) if test_core else (context_core, Components().load(context_core))
    absent = vendor.missing_checkout(core_path, core_record)
    if absent:
        label = f'tile context {manifest}: needs {absent}'
        print('SKIP ' + label, flush=True)
        return None, [label]
    tile = {'name': tile['name'], 'core': str(context_core),
            **{key: str((context.parent / tile[key]).resolve()) if tile[key] else False
               for key in ('instruction_cache', 'data_cache')}}
    if test_core:
        tile['core'] = str(manifest)
    for entry in record.get('entrypoints', {}):
        if entry in ('instruction_cache', 'data_cache'):
            tile[entry] = str(manifest)
    output.mkdir(parents=True, exist_ok=True)
    tile_file = output / 'tile.toml'
    tile_file.write_text(''.join(f'{key} = {json.dumps(value)}\n' if value is not False else f'{key} = false\n'
                                 for key, value in tile.items()))
    # Inherit the test SoC's fabric and memory map while substituting the tile.
    config = output / 'soc.toml'
    fixture = ((manifest.parent / record['test_soc']).resolve() if 'test_soc' in record else
               COMPONENT_FIXTURE)
    config.write_text(f'extends = {json.dumps(str(fixture))}\n'
                      f'tile = {json.dumps(str(tile_file))}\nboot_service = false\n')
    selected = Layout(config, build_root=output / 'layout')
    alone = standalone_benches(record)
    selected.component_unit_tests = [name for name in record.get('test_tile_benches', record.get('unit_tests', []))
                                     if name not in alone]
    return selected, []


def run_tile_component(manifest, record, output):
    selected, skipped = tile_component_layout(manifest, record, output)
    if selected is not None:
        with artifacts.session([output]):
            run_tile_benches(selected, output / 'benches')
    return skipped


def standalone_benches(record):
    """Return the benches that compile on their own; run_bench chooses each one's entry point.

    A core or cache bench does when its name matches the top of an entry point
    outside TILE_ENTRIES. Every bench of another component does."""
    names = list(dict.fromkeys(record.get('unit_tests', [])))
    entries = record.get('entrypoints', {})
    if not entries.keys() & TILE_ENTRIES:
        return names
    tops = {description['top'] for entry, description in entries.items() if entry not in TILE_ENTRIES}
    return [name for name in names if name.removesuffix('_tb') in tops]


def tile_unit_tests(record):
    """Return the benches that run in a tile: a core's or cache's other benches,
    and every bench of a tile's other dependencies."""
    alone = standalone_benches(record) if record.get('entrypoints', {}).keys() & TILE_ENTRIES else []
    return [name for name in record.get('unit_tests', []) if name not in alone]


def component_targets(manifest, output, *, description=None):
    components = Components()
    record = components.load(manifest)
    validate(manifest, record)
    for name in standalone_benches(record):
        yield standalone_target(manifest, name, components, description=description)
    if record.get('entrypoints', {}).keys() & TILE_ENTRIES and record.get('test_tile'):
        selected, _ = tile_component_layout(manifest, record, output)
        if selected is not None:
            yield from tile_targets(selected, description=description)


def run_component(manifest, output, action):
    """Run the component suite, including its declared runners."""
    components = Components()
    record = components.load(manifest)
    validate(manifest, record)
    tile_context = bool(record.get('entrypoints', {}).keys() & TILE_ENTRIES)
    benches = record.get('unit_tests', [])
    skipped = []
    if tile_context:
        standalone = standalone_benches(record)
        benches = tile_unit_tests(record)
        if not record.get('test_tile') and not record.get('test_runners') and (
                benches or record.get('test_tile_benches') or not (standalone or record.get('examples'))):
            raise ValueError(f'{manifest}: unit benches need test_tile or a SoC manifest that installs it')
        if standalone:
            missing(['verilator'], f'sim {manifest}')
        for name in standalone:
            run_bench(manifest, name, output, action, components)
        if record.get('test_tile'):
            skipped += run_tile_component(manifest, record, output)
    elif benches:
        missing(['verilator'], f'sim {manifest}')
        absent = generator.missing(components, manifest)
        if absent:
            skipped = [f'{name}: needs ' + '; '.join(absent) for name in benches]
            for reason in skipped:
                print('SKIP ' + reason, flush=True)
            benches = []
        for name in benches:
            run_bench(manifest, name, output, action, components)
    elif not (record.get('examples') or record.get('test_runners')):
        raise ValueError(f'{manifest} declares no standalone tests')
    skipped += run_runners(manifest, record, output, action)
    action.record['skipped'] = skipped


def run_tile_default(bench, layout, output, action, values):
    """Build or reuse the bench's model in the layout's verify/models; write test.log to output."""
    if values.keys() & bench_cases.SV_OPTIONS or bench.parameters:
        bench_cases.run_default(bench, layout, output, action, values)
        return
    top = bench.top
    private_sources = bench_cases.private_unit_sources(layout, bench.source)
    sources = private_sources or [path for path in layout.files if path.suffix in ('.sv', '.v')]
    optimization = () if bench.runner.get('optimize', True) else ('-O0', '-O1')
    command = [os.environ.get('VERILATOR', 'verilator'), '--binary', '--timing', '--assert',
               *artifacts.MODEL_WARNINGS, '--timescale-override', '1ns/1ps', '--build-jobs', str(artifacts.verilator_jobs()),
               *artifacts.compiler_flags(*optimization),
               *layout.verilator_flags(), '--top-module', top, '-I' + str(bench.source.parent),
               *[f'-G{key}={value}' for key, value in layout.bench_parameters(bench.source).items()],
               '-o', 'simulate', *sources, bench.source]
    model = artifacts.store().bind(artifacts.model_directory(layout.verify_dir, top, command), generated=True)
    # A two-core CI runner can need more than compile_model's default limit for a large bench.
    artifacts.compile_model([*command, '--Mdir', model], model / 'compile.log', timeout=1800)
    output.mkdir(parents=True, exist_ok=True)
    plusargs = ['+FINISH_ON_WFI'] if bench.runner.get('finish_on_wfi') else []
    log = output / 'test.log'
    artifacts.execute([model / 'simulate', *plusargs], log)
    if log.is_file():
        artifacts.emit_bench_skips(log.read_text())
    print(f'PASS {top}: core contract', flush=True)


def tile_targets(layout, *, context='', description=None):
    from scripts.build.test_inventory import tile_benches
    names = getattr(layout, 'component_unit_tests', None)
    if names is None:
        names = tile_benches(layout)
    for name in dict.fromkeys(names):
        source = layout.bench(name + '.sv')
        explicit = description is not None and description.source == source
        bench = description if explicit else simulation_bench(source, layout)
        yield bench_cases.layout_target(bench, layout, honor_description=explicit, default=run_tile_default,
                                        context=context, in_process=True)


def run_tile_benches(layout, output, action=None):
    for target in tile_targets(layout):
        target.run(output / target.name, action, {})


def integration_targets(layout, *, context='', description=None, covers=None):
    for registered in bench_cases.integration_benches(layout):
        explicit = description is not None and description.source == registered.source
        bench = description if explicit else registered
        if covers is not None:
            # A registered description's case key does not limit the suite, so it does not limit this.
            available = bench_cases.available(bench, layout, honor_description=explicit)
            bench = replace(bench, cases=tuple(case for case in available if covers in case.get('covers', [])))
            if not bench.cases:
                continue
        yield bench_cases.layout_target(bench, layout, honor_description=explicit,
                                        context=context, in_process=True)


def distinct_tiles(layout):
    tested = set()
    tiles = layout.tiles if layout.multitile else [layout]
    for tile in tiles:
        identity = tile.tile_path, tile.isa
        if identity not in tested:
            tested.add(identity)
            yield tile


def installed_components(layout, tiles):
    """Return the SoC's components, the manifests outside its tiles' cores and caches, the
    benches that run in its tiles, and the core and cache benches that run on their own."""
    from scripts.build.test_inventory import component_closure, tile_benches
    components, closure = component_closure(layout)
    tile_tests = {name for tile in tiles for name in tile_benches(tile)}
    installed = []
    standalone = []
    for manifest in dict.fromkeys(closure):
        record = components.records[manifest]
        if record.get('entrypoints', {}).keys() & TILE_ENTRIES:
            standalone += [(manifest, name) for name in standalone_benches(record)]
        else:
            installed.append(manifest)
    return components, installed, tile_tests, standalone


def soc_targets(layout, *, context='', description=None):
    tiles = list(distinct_tiles(layout))
    for tile in tiles:
        label = str(tile.tile_path) if len(tiles) > 1 else ''
        yield from tile_targets(tile, context=', '.join(filter(None, (context, label))), description=description)
    components, installed, tile_tests, standalone = installed_components(layout, tiles)
    standalone += [(manifest, name) for manifest in installed
                   for name in components.records[manifest].get('unit_tests', []) if name not in tile_tests]
    for manifest, name in standalone:
        target = standalone_target(manifest, name, components, description=description)
        yield replace(target, context=context)
    yield from integration_targets(layout, context=context, description=description)


def tile_manifests(tiles):
    manifests = {}
    for tile in tiles:
        manifests[tile.core_path] = None
        manifests.update(dict.fromkeys(path for path, _, _ in tile.cache_components.values()))
    return manifests


def run_soc(layout, action, covers=None):
    """Protect the SoC's outputs through unit, runner and integration stages."""
    missing(['verilator'], f'sim {layout.config_path}')
    environment = getattr(action, 'environment', None)
    keys = ('PRISM_VERIFY_SESSION', 'TMPDIR')
    previous = {key: environment.get(key) for key in keys} if isinstance(environment, dict) else {}
    with artifacts.session([layout.verify_dir]):
        if isinstance(environment, dict):
            environment.update({key: os.environ[key] for key in keys if key in os.environ})
        try:
            _run_soc(layout, action, covers)
        finally:
            for key, value in previous.items():
                if value is None:
                    environment.pop(key, None)
                else:
                    environment[key] = value


def _run_soc(layout, action, covers=None):
    """Run each distinct tile, installed components and the composed SoC benches.

    covers keeps the parts its tag names and the cases that list the tag, and
    leaves out the whole-SoC inventory."""
    from scripts.build.test_inventory import report, tile_closure
    selected_tiles = list(distinct_tiles(layout))
    components, installed, tile_tests, standalone = installed_components(layout, selected_tiles)
    targets = list(integration_targets(layout, covers=covers))
    if covers is not None:
        tiles, manifests = require_covered(layout, covers)
        selected_tiles = selected_tiles if tiles else []
        installed = [manifest for manifest in installed if manifest in manifests]
        tile_parts = {manifest for tile in selected_tiles for manifest in tile_closure(tile)[1]}
        standalone = [(manifest, name) for manifest, name in standalone if manifest in tile_parts]
        records = [components.load(manifest) for manifest in [*installed, *tile_manifests(selected_tiles)]]
        part_checks = any(set(record.get('unit_tests', [])) - tile_tests or record.get('examples')
                          or record.get('test_runners') for record in records)
        if not (targets or part_checks or standalone or (selected_tiles and tile_tests)):
            raise ValueError(f'sim: COVERS={covers} selects no bench, example, runner or applicable case')
    for tile in selected_tiles:
        run_tile_benches(tile, tile.verify_dir / 'unit', action)
    output = layout.verify_dir / 'components'
    for manifest, name in standalone:
        run_bench(manifest, name, output / manifest.parent.name, action, components)
    skipped = []
    for manifest in tile_manifests(selected_tiles):
        record = components.load(manifest)
        validate(manifest, record)
        skipped += run_runners(manifest, record, output / manifest.parent.name, action, config=layout.config_path)
    for manifest in installed:
        record = components.load(manifest)
        for name in record.get('unit_tests', []):
            if name not in tile_tests:
                run_bench(manifest, name, output / manifest.parent.name, action, components)
        validate(manifest, record)
        skipped += run_runners(manifest, record, output / manifest.parent.name, action, config=layout.config_path)
    for target in targets:
        target.run(layout.verify_dir / 'system_model' / target.name, action, {})
    warnings = report(layout, layout.verify_dir / 'inventory') if covers is None else []
    if isinstance(getattr(action, 'record', None), dict):
        action.record.setdefault('coverage_warnings', []).extend(warnings)
        action.record.setdefault('skipped', []).extend(skipped)
