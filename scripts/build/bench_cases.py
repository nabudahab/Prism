"""Select declarative bench cases and prepare their software inputs.

Hardware assertions and completion live in the tracked bench. This module
checks case metadata, expands case matrices and program sets, matches
installed SoC contracts, builds inputs and relays simulator PASS/FAIL through
run_sv_test.py. A case whose RAM input or boot-service application compares
with Spike runs instead on a cached Verilator model through run_program, which
supplies the image, trace, dump and limit plusargs.
"""
from collections.abc import Callable
from dataclasses import dataclass, replace
import hashlib
import itertools
import json
import os
from pathlib import Path
import re
import sys
import subprocess
import zlib

from scripts.build import artifacts, dcache, isa, manifests, simulators
from scripts.build.bench_bindings import machine_timer, role_pins, roles
from scripts.build.isolation import TOKEN


ROOT = Path(__file__).resolve().parents[2]
# Plusargs the program runner supplies to cases that compare with Spike.
RUNNER_PLUSARGS = ('IMAGE', 'TRACE', 'DUMP', 'LATENCY', 'MAX_CYCLES', 'CACHE_DUMP',
                   'EXPECTED', 'EXPECTED_MASK', 'FINISH_ON_WFI')
ASSEMBLY = ('.s', '.asm')
SV_OPTIONS = {'SIMULATOR', 'GUI', 'ARGS', 'MAX_CYCLES', 'MAX_INSTRUCTIONS'}
INPUT_KEY = re.compile(r'\{([A-Za-z_][A-Za-z0-9_.]*)\}')


@dataclass(frozen=True)
class BenchTarget:
    name: str
    source: Path
    cases: tuple
    run: Callable
    context: str = ''


def matches_bench(target, selector):
    return target.source == selector if selector.is_absolute() else target.name == selector.stem


def find_target(targets, selector, case_name, *, verb='sim'):
    """Resolve a bench or case among the applicable cases in a suite.

    Tiles that configure one core or cache differently share its benches, so a
    bench that only those copies match runs once for each.
    """
    if selector is not None:
        matches = [target for target in targets if matches_bench(target, selector)]
        if not matches:
            raise ValueError(f'{verb}: no bench matches BENCH={selector}')
        targets = matches
    if case_name is not None:
        targets = [target for target in targets if case_name in target.cases]
        if not targets:
            scope = f'BENCH={selector}' if selector is not None else 'this manifest'
            raise ValueError(f'{verb}: no applicable CASE={case_name} in {scope}')
    if len(targets) > 1 and len({target.source for target in targets}) == 1:
        def run(output, *arguments):
            for index, target in enumerate(targets):
                print(f'{target.name}: {target.context or "default context"}', flush=True)
                target.run(output / str(index), *arguments)

        return replace(targets[0], run=run)
    if len(targets) > 1:
        benches = ', '.join(dict.fromkeys(
            f'{target.name} ({target.context})' if target.context else target.name for target in targets))
        value = f'CASE={case_name}' if case_name is not None else f'BENCH={selector}'
        raise ValueError(f'{verb}: {value} is ambiguous in {benches}. Set BENCH to the desired bench name or file')
    return targets[0]


def reject_options(values, options, mode, use):
    rejected = sorted(values.keys() & options)
    if rejected:
        raise ValueError(f'sim: {mode} does not accept {", ".join(rejected)}. {use}')


def _strings(value, label):
    if not isinstance(value, list) or any(not isinstance(item, str) or not item for item in value):
        raise ValueError(f'{label} must be a list of nonempty strings')


def _matches(pattern, label):
    """Files that one repository-relative glob names, sorted."""
    if Path(pattern).is_absolute() or '..' in Path(pattern).parts:
        raise ValueError(f'{label}: {pattern!r} must be a glob relative to the repository root')
    matches = sorted(path.resolve() for path in ROOT.glob(pattern) if path.is_file())
    if not matches:
        raise ValueError(f'{label}: {pattern!r} matches no file')
    return matches


# <axis> or <axis.field>, in the characters of a bare TOML key. _substitute fills
# the runtime {name} placeholders later, so one string can hold both kinds.
AXIS = re.compile(r'<([A-Za-z0-9_.-]+)>')


def _fill(item, values, used):
    """Replace the placeholders in every string of item and add their names to used.

    A string that is only a placeholder becomes the value with its type.
    Inside a longer string the value is text, such as 7, true or 2026-01-31."""
    if isinstance(item, dict):
        return {key: _fill(value, values, used) for key, value in item.items()}
    if isinstance(item, list):
        return [_fill(value, values, used) for value in item]
    if not isinstance(item, str):
        return item

    def text(match):
        value = values.get(match[1])
        return str(value).lower() if isinstance(value, bool) else str(value)

    names = AXIS.findall(item)
    used.update(names)
    if names and item == f'<{names[0]}>':
        return values.get(names[0])
    return AXIS.sub(text, item)


def expand_matrix(record, manifest):
    """Expand a record with a matrix into one record per combination of axis values.

    The first axis changes slowest. <axis> stands for the axis value, or
    <axis.field> for one field of a table value."""
    if 'matrix' not in record:
        return [record]
    label = f'{manifest}: case {record.get("name")}'
    template = dict(record)
    axes = template.pop('matrix')
    for axis, choices in axes.items():
        if not isinstance(choices, list) or not choices:
            raise ValueError(f'{label}: matrix.{axis} must be a nonempty array')
    result = []
    for combination in itertools.product(*axes.values()):
        values = {}
        for axis, value in zip(axes, combination):
            fields = ({f'{axis}.{field}': item for field, item in value.items()} if isinstance(value, dict)
                      else {axis: value})
            if not fields or fields.keys() & values.keys():
                raise ValueError(f'{label}: matrix.{axis} has an empty table or repeats a placeholder')
            values.update(fields)
        used = set()
        result.append(_fill(template, values, used))
        unmatched = used ^ values.keys()
        if unmatched:
            name = min(unmatched)
            problem = 'is not a matrix axis or field' if name in used else 'is in matrix but unused'
            raise ValueError(f'{label}: <{name}> {problem}')
    return result


def _expand_sets(record, label):
    """Expand a program input with sources or stress_seeds into one case per program.

    Expanded names are <case>/<source stem> or <case>/seed<NN>. Each keeps
    the base case's CASE value and every other field."""
    programs = record.get('programs', [])
    sets = [index for index, program in enumerate(programs)
            if isinstance(program, dict) and ('sources' in program or 'stress_seeds' in program)]
    for program in programs:
        if isinstance(program, dict) and 'exclude' in program and 'sources' not in program:
            raise ValueError(f'{label}: exclude applies to a program with sources')
        if isinstance(program, dict) and 'stress_length' in program and 'stress_seeds' not in program:
            raise ValueError(f'{label}: stress_length applies to a program with stress_seeds')
    if not sets:
        return [record]
    if len(sets) > 1:
        raise ValueError(f'{label}: only one program input can expand over sources or stress_seeds')
    index = sets[0]
    program = programs[index]
    if sum(key in program for key in ('source', 'sources', 'stress_seeds')) != 1:
        raise ValueError(f'{label}: program {program.get("name")} takes one of source, sources or stress_seeds')
    if 'sources' in program:
        _strings(program['sources'], label + '.sources')
        _strings(program.get('exclude', []), label + '.exclude')
        excluded = {path for pattern in program.get('exclude', []) for path in _matches(pattern, label)}
        selected = list(dict.fromkeys(path for pattern in program['sources']
                                      for path in _matches(pattern, label) if path not in excluded))
        if not selected:
            raise ValueError(f'{label}: exclude removes every source')
        stems = [path.stem for path in selected]
        repeated = sorted({stem for stem in stems if stems.count(stem) > 1})
        if repeated:
            raise ValueError(f'{label}: sources share the stem {repeated[0]!r}; expanded names need unique stems')
        variants = [(path.stem, {'source': str(path)}) for path in selected]
    else:
        seeds = program['stress_seeds']
        length = program.get('stress_length', 256)
        if type(seeds) is not int or not 1 <= seeds <= 64:
            raise ValueError(f'{label}: stress_seeds must be an integer from 1 to 64')
        if type(length) is not int or not 1 <= length <= 2048:
            raise ValueError(f'{label}: stress_length must be an integer from 1 to 2048')
        if program.get('kind', 'ram') != 'ram':
            raise ValueError(f'{label}: stress_seeds generates a RAM program')
        variants = [(f'seed{seed:02d}', {'stress_seed': seed, 'stress_length': length}) for seed in range(seeds)]
    result = []
    for suffix, changes in variants:
        expanded = {key: value for key, value in program.items()
                    if key not in ('sources', 'exclude', 'stress_seeds', 'stress_length')}
        expanded.update(changes)
        variant = {**record, 'name': f'{record["name"]}/{suffix}', 'case': record.get('case', record['name']),
                   'programs': [*programs[:index], expanded, *programs[index + 1:]]}
        result.append(variant)
    return result


# A literal adjacent case include participates in the bench's fixture selection.
BENCH_TOKEN = re.compile(r'`include[ \t]+"([^"\n]+\.svh)"|' + TOKEN.pattern)


def bench_sources(source, include_dirs=()):
    """Yield each bench file and its code with comments and string literals masked."""
    pending = [source]
    visited = set()
    while pending:
        path = pending.pop()
        if path in visited:
            continue
        visited.add(path)
        includes = []

        def mask(match):
            if match[1]:
                for directory in (path.parent, *include_dirs):
                    included = directory / match[1]
                    if included.is_file():
                        includes.append(included.resolve())
                        break
                return ' '
            return ' ' if match[0].startswith(('//', '/*', '"')) else match[0]

        yield path, BENCH_TOKEN.sub(mask, path.read_text())
        pending.extend(reversed(includes))


def bench_instantiates(source, module):
    """Look for a fixture in the top or in an adjacent case include."""
    instance = re.compile(r'\b' + re.escape(module) + r'\b\s*(?:#\s*\(|[A-Za-z_][A-Za-z0-9_$]*\s*\()')
    return any(instance.search(code) for _, code in bench_sources(source))


def integration_benches(layout):
    from scripts.build.objects import bench

    paths = sorted((ROOT / 'testbench/soc').glob('*.toml'), key=lambda path: (path.stem != 'system_tb', path))
    return [bench(path, layout) for path in paths
            if manifests.read(path).get('runner', {}).get('integration_suite')]


def private_unit_sources(layout, source):
    core = layout.core
    if core.get('unit_full_sources'):
        return []
    directories = [layout.core_root / item for key in ('include_dirs', 'test_dirs') for item in core.get(key, [])]
    if source.is_relative_to(layout.core_root) or any(source.is_relative_to(path.resolve()) for path in directories):
        return [(layout.core_root / item).resolve()
                for item in core.get('capabilities', {}).get('private_unit_sources', [])]
    return []


def default_program_bench(layout, program, *, verb='sim'):
    from scripts.build.objects import simulation_bench

    if program.suffix == '.c':
        return simulation_bench('system_tb', layout)
    if program.suffix.lower() not in ASSEMBLY:
        raise ValueError(f'{verb}: PROGRAM needs RAM-linked .c, .S, .s or .asm')
    tile = layout.tiles[0] if layout.multitile else layout
    descriptions = [simulation_bench(name, tile) for name in tile.core.get('unit_tests', [])]
    defaults = [bench for bench in descriptions if bench.runner.get('default_assembly')]
    if len(defaults) != 1:
        raise ValueError(f'{verb}: the selected tile must declare one default assembly bench. Set BENCH explicitly')
    return defaults[0]


def program_record(bench, case):
    """A record whose RAM input runs on a bench that writes retirement records."""
    if bench.runner.get('program') == 'c':
        return case.get('case', case['name']) == 'program'
    return (bench.runner.get('program') == 'assembly' and
            any(program.get('kind', 'ram') == 'ram' for program in case.get('programs', [])))


def tiles(layout):
    return layout.tiles if getattr(layout, 'multitile', False) else [layout]


def streams_retirements(layout):
    """Every installed tile publishes retirement records."""
    return all(tile.core.get('retirement_stream', False) for tile in tiles(layout))


def reference_program(case, layout=None):
    """The input that the runner compares with Spike, or None.

    A boot-service application compares on a layout with a boot service whose
    tiles all publish retirement records; elsewhere its case runs without Spike."""
    program = next((program for program in case.get('programs', []) if program.get('reference')), None)
    if (program is not None and program.get('kind', 'ram') == 'application' and layout is not None and
            not (layout.boot_service and streams_retirements(layout))):
        return None
    return program


def load_cases(records, bench):
    """Validate every case before evaluating applicability or building inputs."""
    if not records:
        raise ValueError(f'{bench.manifest}: needs at least one [[cases]] entry')
    names = set()
    result = []
    # Each matrix combination expands its own program set.
    for record in [variant for record in records for variant in expand_matrix(record, bench.manifest)]:
        name = record.get('name')
        label = f'{bench.manifest}: case {name if isinstance(name, str) else "(unnamed)"}'
        if not isinstance(name, str) or not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_-]*', name) or name in names:
            raise ValueError(f'{label}: name must be unique and use letters, digits, underscores or hyphens')
        for case in _expand_sets(dict(record), label):
            if case['name'] in names:
                raise ValueError(f'{label}: name must be unique and use letters, digits, underscores or hyphens')
            names.add(case['name'])
            result.append(_load_case(case, bench, f'{bench.manifest}: case {case["name"]}'))
    return result


def _load_case(case, bench, label):
    if 'memory' in case:
        memory = case['memory']
        if not isinstance(memory, str) or not memory:
            raise ValueError(f'{label}: memory must name a memory-map TOML')
        memory = (bench.manifest.parent / memory).resolve()
        manifests.load(memory, manifests.MEMORY)
        case['memory'] = memory
    if 'image' in case and (not isinstance(case['image'], str) or not case['image']):
        raise ValueError(f'{label}: image must be a path string or named input placeholder')
    if not isinstance(case.get('case', case['name']), str):
        raise ValueError(f'{label}: case must be a string (the CASE parameter value)')
    parameters = {**bench.parameters, **case.get('parameters', {})}
    if 'CASE' in parameters:
        raise ValueError(f'{label}: use case for CASE, not parameters.CASE')
    replace(bench, parameters=parameters).validate_parameters()
    _strings(case.get('plusargs', []), label + '.plusargs')
    _strings(case.get('covers', []), label + '.covers')
    _strings(case.get('covers_interfaces', []), label + '.covers_interfaces')
    for field in ('max_cycles', 'max_instructions', 'memory_latency', 'timeout'):
        if field in case and (type(case[field]) is not int or case[field] < 1):
            raise ValueError(f'{label}: {field} must be a positive integer')
    when = case.get('when', {})
    manifests.validate(when, manifests.BENCH_WHEN, label)
    for field, value in when.items():
        if field in ('coherent', 'reset_source', 'boot_service', 'retirement_stream', 'timer_irq', 'service_irq',
                     'tile_clocks'):
            if type(value) is not bool:
                raise ValueError(f'{label}: when.{field} must be true or false')
        elif field in ('min_harts', 'max_harts', 'min_ram_bytes', 'max_ram_bytes'):
            if type(value) is not int or value < 1:
                raise ValueError(f'{label}: when.{field} must be a positive integer')
        elif field in ('core_capabilities', 'data_cache_capabilities'):
            if not isinstance(value, dict) or any(type(expected) is not bool for expected in value.values()):
                raise ValueError(f'{label}: when.{field} values must be true or false')
        else:
            _strings(value, label + '.when.' + field)
    if 'distinct_inputs' in when:
        inputs = when['distinct_inputs']
        if len(inputs) < 2 or len(set(inputs)) != len(inputs):
            raise ValueError(f'{label}: when.distinct_inputs requires at least two different bench signals')
    if when.get('min_harts', 1) > when.get('max_harts', sys.maxsize):
        raise ValueError(f'{label}: min_harts exceeds max_harts')
    runs_program = program_record(bench, case)
    native = runs_program and bench.runner.get('program') == 'assembly'
    programs = []
    program_names = set()
    for item in case.get('programs', []):
        program = dict(item)
        key = program.get('name')
        if not isinstance(key, str) or not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', key) or key in program_names:
            raise ValueError(f'{label}: program names must be unique identifiers')
        program_names.add(key)
        kind = program.get('kind', 'ram')
        if kind not in ('image', 'ram', 'application', 'upload', 'loader'):
            raise ValueError(f'{label}: unknown program kind {kind!r}')
        if 'stress_seed' in program:
            if not native:
                raise ValueError(f'{label}: stress programs require a bench that runs RAM-linked assembly')
        elif kind != 'loader':
            source = program.get('source')
            if not isinstance(source, str) or not source:
                raise ValueError(f'{label}: program {key} needs source')
            source = (bench.manifest.parent / source).resolve()
            if not source.exists():
                raise ValueError(f'{label}: program source does not exist: {source}')
            program['source'] = source
            if source.is_dir() and (kind not in ('application', 'upload') or
                                    not program.get('build') or not program.get('elf')):
                raise ValueError(f'{label}: application directory needs build argv and elf')
            if native and kind == 'ram' and source.suffix.lower() not in ASSEMBLY:
                raise ValueError(f'{label}: this bench runs RAM-linked assembly (.S, .s or .asm)')
        if kind == 'image' and program.get('region') not in ('rom', 'ram'):
            raise ValueError(f'{label}: image program needs region = rom or ram')
        if 'parameter' in program and (not isinstance(program['parameter'], str) or
                not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', program['parameter'])):
            raise ValueError(f'{label}: program parameter must be an SV identifier')
        if program.get('parameter') in ('EXTENSIONS', 'NUM_HARTS', 'CASE'):
            raise ValueError(f'{label}: program parameter is owned by the SoC or case')
        for field in ('clock_hz', 'peripheral_hz', 'baud', 'timeout_ms'):
            if field in program and (type(program[field]) is not int or program[field] < 1):
                raise ValueError(f'{label}: program {field} must be a positive integer')
        if 'fill_word' in program and (kind not in ('application', 'upload') or
                type(program['fill_word']) is not int or not 0 <= program['fill_word'] < 2**32):
            raise ValueError(f'{label}: fill_word must be an unsigned 32-bit integer')
        if 'reference' in program and type(program['reference']) is not bool:
            raise ValueError(f'{label}: reference must be true or false')
        if program.get('reference') and not ((kind == 'ram' and runs_program) or kind == 'application'):
            raise ValueError(f'{label}: reference applies to a RAM-linked program case or a boot-service application')
        if program.get('reference') and kind == 'application' and ('image' not in case or Path(program['source']).is_dir()):
            raise ValueError(f'{label}: a Spike-compared application is a C source that the case passes as image')
        if kind == 'ram' and runs_program:
            program.setdefault('reference', True)
        if program.get('reference') and 'parameter' in program:
            raise ValueError(f'{label}: a Spike-compared RAM input reaches the bench through IMAGE, not parameter')
        for field in ('defines', 'build', 'symbols'):
            _strings(program.get(field, []), label + '.programs.' + field)
        if 'elf' in program and (not isinstance(program['elf'], str) or not program['elf']):
            raise ValueError(f'{label}: elf must be a path string')
        programs.append(program)
    case['programs'] = programs
    if sum(program.get('reference', False) for program in programs) > 1:
        raise ValueError(f'{label}: only one input can set reference = true')
    compared = reference_program(case) is not None
    if 'max_instructions' in case and not compared:
        raise ValueError(f'{label}: max_instructions limits a Spike-compared program')
    if 'memory_latency' in case and not bench.runner.get('accepts_latency'):
        raise ValueError(f'{label}: memory_latency requires runner.accepts_latency')
    if compared:
        owned = [value for value in case.get('plusargs', [])
                 if value.removeprefix('+').split('=', 1)[0] in RUNNER_PLUSARGS]
        if owned:
            raise ValueError(f'{label}: the program runner supplies {owned[0].removeprefix("+").split("=", 1)[0]}; '
                             'remove it from plusargs')
    return case


def applicable(case, layout):
    """Match every condition against the selected hardware or program compiler."""
    when = case.get('when', {})
    devices = layout.peripherals
    count = layout.config.get('num_tiles', 1)
    bound = roles(layout)
    tile_layouts = tiles(layout)
    if not set(when.get('devices', [])) <= bound.keys():
        return False
    if any(alias not in bound or bound[alias]['irq_bit'] is None
           for alias in when.get('device_interrupts', [])):
        return False
    if any(alias not in bound or bound[alias].get('exempt_bit') is None for alias in when.get('exempt', [])):
        return False
    if inputs := when.get('distinct_inputs'):
        pins = dict(role_pins(bound))
        ports = layout.assembly['peripheral_ports']
        connected = {pins[signal] for signal in inputs if signal in pins and ports[pins[signal]]['direction'] == 'input'}
        if len(connected) != len(inputs):
            return False
    # A request from a different device cannot pace this program's transfers.
    # Leave unknown placeholders to the input validator.
    for program in case.get('programs', []):
        for argument in (*program.get('defines', []), *program.get('build', [])):
            for key in INPUT_KEY.findall(argument):
                alias, separator, output = key.partition('.request.')
                device = bound.get(alias)
                if (separator and device and output in device['data'].get('dma_requests', {}) and
                        output not in device.get('dma_requests', {})):
                    return False
    if not when.get('min_ram_bytes', 1) <= layout.memory['ram_bytes'] <= when.get('max_ram_bytes', sys.maxsize):
        return False
    sets = {
        'peripherals': {device['data'].get('name') for device in devices},
        'regions': {device['region'] for device in devices},
        'interrupts': {device.get('interrupt') for device in devices},
        'ports': set(layout.assembly['peripheral_ports']),
        'dma_requests': {line for device in devices for line in device.get('dma_requests', {}).values()},
    }
    for key, installed in sets.items():
        if not set(when.get(key, [])) <= installed:
            return False
    extensions = set(when.get('extensions', []))
    if extensions:
        march = layout.software_target['compiler']['march']
        compiled = set(isa.implied_extensions(isa.parse(march)))
    for tile in tile_layouts:
        data_cache = tile.cache_components.get('data', (None, None, {}))[2]
        for key, component in (('core_capabilities', tile.core), ('data_cache_capabilities', data_cache)):
            capabilities = component.get('capabilities', {})
            if any(capabilities.get(name) is not value for name, value in when.get(key, {}).items()):
                return False
        if extensions:
            capabilities = tile.core['capabilities']
            native = set(capabilities['native_extensions'])
            custom = set(capabilities.get('custom_extensions', []))
            if not extensions <= native or not extensions <= compiled | custom:
                return False
    if any(set(when.get('absent_extensions', [])) & set(tile.core['capabilities']['native_extensions']) for tile in tile_layouts):
        return False
    values = {
        'coherent': 'coherent' in layout.fabric.get('interfaces', {}),
        'reset_source': any('reset_source' in device['data'] for device in devices),
        'service_irq': any('interrupt_controller' in device['data'] and
                           device['base'] == layout.memory['mmio']['regions'].get('irq', {}).get('base')
                           for device in bound.values()),
        'timer_irq': machine_timer(layout) is not None,
        'boot_service': bool(layout.boot_service),
        'retirement_stream': streams_retirements(layout),
        'tile_clocks': not layout.tile_clock_gaps(),
    }
    return (all(key not in when or when[key] == value for key, value in values.items()) and
            when.get('min_harts', 1) <= count <= when.get('max_harts', sys.maxsize))


def select(bench, layout, *, all_cases=False):
    cases = available(bench, layout, honor_description=not all_cases)
    if not cases:
        raise ValueError(f'{bench.manifest}: no applicable case for {layout.config_path}')
    return cases if all_cases else cases[:1]


def available(bench, layout, *, honor_description=True):
    supported = bench.runner.get('external_memory_cases') if getattr(layout, 'external_memory', False) else None
    return [case for case in bench.cases
            if (supported is None or case.get('case', case['name']) in supported)
            and (not honor_description or bench.case_name in (None, case['name']))
            and (layout is None or applicable(case, layout))]


def ad_hoc_program(bench, program, values):
    suffix = program.suffix
    if bench.runner.get('program') == 'c':
        if suffix != '.c':
            raise ValueError(f'sim: {bench.top} runs RAM-linked C. Choose an assembly program bench for {suffix}')
        if bench.parameters.get('CASE') == '"coherent_program"':
            return {'name': program.stem, 'case': 'coherent_program', 'plusargs': ['FINISH_ON_WFI'],
                    'programs': [{'name': 'program', 'source': program, 'kind': 'application'}],
                    'image': '{program.image}'}
        mode = 'program'
    elif bench.runner.get('program') == 'assembly':
        if suffix.lower() not in ASSEMBLY:
            raise ValueError(f'sim: {bench.top} runs RAM-linked assembly. Use BENCH=system_tb for RAM-linked C')
        mode = ''
    else:
        raise ValueError(f'sim: {bench.top} takes no PROGRAM. Choose a program bench')

    return {'name': program.stem, 'case': mode,
            'programs': [{'name': 'program', 'source': program, 'reference': True}],
            'max_instructions': values.get('MAX_INSTRUCTIONS', 5_000_000)}


def run_records(bench, records, layout, output, action, values, *, in_process=False):
    if not records:
        raise ValueError(f'sim: {bench.top} has no applicable cases for {layout.config_path}')
    compared = [case for case in records if reference_program(case, layout) is not None]
    if compared:
        reject_options(values, {'ARGS', 'GUI'}, 'Spike-compared cases', 'Use CASE to choose a non-reference case')
        if values.get('SIMULATOR', 'verilator') != 'verilator':
            raise ValueError('sim: Spike-compared cases use SIMULATOR=verilator')
    if len(compared) != len(records):
        reject_options(values, {'MAX_INSTRUCTIONS'}, 'cases without Spike comparison',
                       'Use CASE to choose a Spike-compared case')
    for case in records:
        if 'MAX_INSTRUCTIONS' in values:
            case = {**case, 'max_instructions': values['MAX_INSTRUCTIONS']}
        run_case(bench, case, layout, output / case['name'], action=action,
                 simulator=values.get('SIMULATOR', 'verilator'), max_cycles=values.get('MAX_CYCLES'),
                 extra_args=[*values.get('ARGS', []), *(['--gui'] if values.get('GUI') else [])],
                 in_process=in_process)


def _run_sv_test(arguments, layout, output, action, *, in_process, label):
    if action is not None and not in_process:
        action.python('scripts/run_sv_test.py', *arguments, config=layout.config_path)
        return

    from scripts import run_sv_test
    # Several tile slots share a SoC path but have different sources and ISA settings.
    selection = run_sv_test.arguments(list(map(str, arguments)), layout=layout)
    if run_sv_test.run(*selection):
        raise RuntimeError(f'{label} failed; see {output}')


def run_default(bench, layout, output, action, values, *, in_process=False):
    reject_options(values, {'MAX_INSTRUCTIONS'}, 'a bench without a Spike-compared case',
                   'Use PROGRAM or choose a Spike-compared CASE')
    image = values.get('IMAGE')
    if image is not None and not bench.runner.get('program'):
        raise ValueError(f'sim: {bench.top} takes no IMAGE. Choose a program bench')
    arguments = [bench.source, '--top', bench.top, '--output', output,
                 '--simulator', values.get('SIMULATOR', 'verilator'),
                 '--max-cycles', dcache.cycle_limit(5_000_000, layout, explicit=values.get('MAX_CYCLES')),
                 '--num-harts', layout.config.get('num_tiles', 1)]
    if bench.manifest is not None:
        arguments += ['--description', bench.manifest]
    if bench.memory_latency is not None:
        arguments += ['--latency', bench.memory_latency]
    if image is not None:
        arguments += ['--image', image]
    if values.get('GUI'):
        arguments.append('--gui')
    for name, value in bench.parameters.items():
        arguments += ['--parameter', f'{name}={value}']
    arguments.extend(values.get('ARGS', []))
    _run_sv_test(arguments, layout, output, action, in_process=in_process, label=bench.top)


def layout_target(bench, layout, *, honor_description=True, default=run_default, context='', in_process=False):
    records = available(bench, layout, honor_description=honor_description)

    def run(output, action, values, case_name=None):
        if bench.cases:
            if not records and case_name is None:
                print(f'SKIP {bench.top}: no applicable cases for {layout.config_path}', flush=True)
                return
            selected = [case for case in records if case_name in (None, case['name'])]
            run_records(bench, selected, layout, output, action, values, in_process=in_process)
        else:
            default(bench, layout, output, action, values, in_process=in_process)

    return BenchTarget(bench.top, bench.source, tuple(case['name'] for case in records), run, context)


def _substitute(value, substitutions):
    if not isinstance(value, str):
        return value
    def substitute(match):
        key = match[1]
        if key not in substitutions:
            raise ValueError(f'Unknown bench input {{{key}}}')
        return str(substitutions[key])
    return INPUT_KEY.sub(substitute, value)


def prepare(bench, case, layout, output):
    """Return elaboration values and runtime arguments after building named inputs."""
    from scripts.build_image import build as build_image
    from scripts.firmware import build, word_image
    output = Path(output).resolve()
    output.mkdir(parents=True, exist_ok=True)
    substitutions = {'root': layout.root, 'soc': layout.config_path, 'output': output,
                     **{key: value for key, value in layout.memory.items() if isinstance(value, int)}}
    # Bench role names stay stable when the SoC changes device names or addresses.
    for alias, device in roles(layout).items():
        substitutions[alias + '.name'] = device['name']
        substitutions[alias + '.base'] = device['base']
        substitutions[alias + '.exempt'] = device.get('exempt_bit')
        source = device['irq_bit']
        substitutions[alias + '.irq_bit'] = source or 0
        substitutions[alias + '.irq_mask'] = (1 << source) if source is not None else 0
        substitutions[alias + '.irq_claim_id'] = source + 1 if source is not None else 0
        for output_pin, line in device.get('dma_requests', {}).items():
            substitutions[alias + '.request.' + output_pin] = layout.memory['dma_requests'][line]
    parameters = {**bench.parameters, **case.get('parameters', {})}
    if re.search(r'\bparameter\s+(?:string\s+)?CASE\b', bench.source.read_text()):
        parameters['CASE'] = json.dumps(case.get('case', case['name']))
    runs_program = program_record(bench, case)
    runtime_image = None
    for program in case['programs']:
        name = program['name']
        work = output / 'inputs' / name
        work.mkdir(parents=True, exist_ok=True)
        kind = program.get('kind', 'ram')
        source = program.get('source')
        image = work / 'image.hex'
        elf = work / 'program.elf'
        if kind == 'ram' and runs_program:
            from verification import program_io
            if 'stress_seed' in program:
                from verification.generate_stress import generate_program
                source = generate_program(program['stress_seed'], program['stress_length'], work,
                                          layout.software_target['compiler']['march'])
            program_io.prepare_program(
                source, work, layout=layout,
                defines=[_substitute(value, substitutions) for value in program.get('defines', [])])
        elif kind == 'image' or (kind == 'ram' and source.suffix.lower() in ASSEMBLY):
            build_image(source, image, program.get('region', 'ram'),
                        defines=[_substitute(value, substitutions) for value in program.get('defines', [])],
                        march=layout.software_target['compiler']['march'], selected_layout=layout,
                        **({'elf_output': elf} if program.get('symbols') else {}))
        elif kind == 'ram':
            # program_io owns the benchmark_main C startup and RAM link contract.
            artifacts.execute([sys.executable, layout.root / 'verification/program_io.py',
                               'prepare', source, work], work / 'prepare.log',
                              env={**os.environ, 'CONFIG': str(layout.config_path)}, timeout=600)
        elif kind == 'loader':
            build('loader', work, selected_layout=layout,
                  **{field: program.get(field, default) for field, default in
                     (('clock_hz', 100_000_000), ('peripheral_hz', 100_000_000),
                      ('baud', 115200), ('timeout_ms', 1000))})
            image = work / 'boot_rom.mem'
        else:
            if source.is_dir():
                values = {**substitutions, 'source': source, 'output': work}
                artifacts.execute([_substitute(word, values) for word in program['build']],
                                  work / 'build.log', cwd=source, timeout=600)
                elf = source / _substitute(program['elf'], values)
                from scripts.uart_upload import load_image
                from scripts.build.software import boot_service, runtime_profile
                profile = runtime_profile(layout, boot_service(layout)['runtime'])
                capacity = layout.memory['ram_bytes'] - profile['stack_bytes'] * layout.software_target['hart_count']
                payload = load_image(elf, layout.memory['ram_base'], capacity)
            else:
                build('app', work, source, selected_layout=layout, defines=[_substitute(value, substitutions) for value in program.get('defines', [])])
                elf = work / 'program.elf'
                payload = (work / 'program.bin').read_bytes()
            (work / 'payload.hex').write_text(''.join(f'{byte:02x}\n' for byte in payload))
            capacity = len(payload) if layout.external_memory else layout.memory['ram_bytes']
            image.write_text(word_image(payload, capacity, program.get('fill_word', 0)))
            substitutions.update({f'{name}.elf': elf, f'{name}.payload': work / 'payload.hex',
                                  f'{name}.bytes': len(payload), f'{name}.crc': f'{zlib.crc32(payload):08x}'})
        if program.get('symbols'):
            tool = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'nm'
            result = subprocess.check_output([tool, str(elf)], text=True)
            (work / 'symbols.txt').write_text(result)
            symbols = {parts[2]: int(parts[0], 16) for line in result.splitlines()
                       if len(parts := line.split()) == 3}
            for symbol in program['symbols']:
                if symbol not in symbols:
                    raise ValueError(f'{source}: ELF symbol {symbol!r} is missing')
                substitutions[f'{name}.symbol.{symbol}'] = symbols[symbol]
                substitutions[f'{name}.hex.{symbol}'] = f'{symbols[symbol]:x}'
        substitutions[f'{name}.image'] = image
        if kind == 'ram':
            if runtime_image is not None:
                raise ValueError('A case may supply one RAM execution image; use application inputs for multiple uploads')
            runtime_image = image
        if 'parameter' in program:
            parameters[program['parameter']] = json.dumps(str(image))
    # Expand arguments after every input has contributed its paths and symbols.
    parameters = {key: _substitute(value, substitutions) for key, value in parameters.items()}
    plusargs = [_substitute(value.removeprefix('+'), substitutions) for value in case.get('plusargs', [])]
    if 'image' in case:
        runtime_image = Path(_substitute(case['image'], substitutions))
        if not runtime_image.is_absolute():
            runtime_image = bench.manifest.parent / runtime_image
        reference = reference_program(case, layout)
        if reference is not None:
            expected = substitutions[reference['name'] + '.image']
            if runtime_image.resolve() != expected.resolve() and (
                    not runtime_image.is_file() or runtime_image.read_bytes() != expected.read_bytes()):
                raise ValueError(f'{bench.manifest}: case {case["name"]}: image {runtime_image} differs '
                                 f'from the Spike input {reference["name"]} at {expected}')
    return parameters, plusargs, runtime_image


def run_case(bench, case, layout, output, *, simulator='verilator', max_cycles=None, extra_args=(),
             action=None, in_process=False):
    if 'memory' in case:
        raise ValueError(f'{bench.manifest}: memory fixtures apply to standalone component benches')
    if reference_program(case, layout) is not None:
        from scripts.build.component_tests import missing
        absent = missing(['spike'], f'{bench.top} case={case["name"]}')
        if absent:
            reason = f'{bench.top} case={case["name"]}: needs ' + '; '.join(absent)
            print('SKIP ' + reason, flush=True)
            record = getattr(action, 'record', None)
            if isinstance(record, dict):
                record.setdefault('skipped', []).append(reason)
            return
        if simulator != 'verilator' or extra_args:
            raise ValueError(f'{bench.top} case={case["name"]}: the Spike comparison runs a cached Verilator '
                             'model; set reference = false in a copy of the record to use SIMULATOR or ARGS')
        run_program(bench, case, layout, output, max_cycles=max_cycles, action=action)
        return
    native = program_record(bench, case) and bench.runner.get('program') == 'assembly'
    parameters, plusargs, image = prepare(bench, case, layout, output)
    # A case written for Spike comparison gets the runner's completion plusarg
    # when its tiles publish no retirement records to compare.
    if reference_program(case) is not None and bench.runner.get('finish_on_wfi'):
        plusargs.append('FINISH_ON_WFI')
    arguments = [bench.source, '--top', bench.top, '--output', output, '--simulator', simulator,
                 '--num-harts', layout.config.get('num_tiles', 1), '--no-finish-on-wfi',
                 '--max-cycles', dcache.cycle_limit(case.get('max_cycles', 5_000_000), layout, explicit=max_cycles),
                 '--timeout', case.get('timeout', 900)]
    # The native program harness reports completion without a PASS marker.
    if not native:
        arguments.append('--require-pass')
    latency = case.get('memory_latency', bench.memory_latency)
    if bench.manifest is not None:
        arguments += ['--description', bench.manifest]
    if latency is not None:
        arguments += ['--latency', latency]
    if image is not None:
        arguments += ['--image', image]
    for key, value in parameters.items():
        arguments += ['--parameter', f'{key}={value}']
    for value in plusargs:
        arguments += ['--plusarg', value]
    arguments += list(extra_args)
    label = f'{bench.top} case={case["name"]}'
    _run_sv_test(arguments, layout, output, action, in_process=in_process, label=label)
    print(f'PASS {label}', flush=True)


def model_parameters(bench, case, layout, parameters):
    """Elaboration values of a program case's model.

    Cases that differ only in program, latency or limits share these values
    and therefore one model. The native harness ignores CASE, so it is left out."""
    values = {**layout.bench_parameters(bench.source), **parameters, 'PROGRAM': '1'}
    if bench.top == 'system_tb':
        values['NUM_HARTS'] = str(layout.config.get('num_tiles', 1))
    else:
        values.pop('CASE', None)
    return {key: str(value) for key, value in values.items()}


def model_directory(bench, layout, parameters):
    """One model directory per layout, bench, top and elaboration values."""
    identity = json.dumps({'layout': str(layout.verify_dir), 'bench': str(bench.source), 'top': bench.top,
                           'parameters': parameters}, sort_keys=True)
    return layout.verify_dir / 'models' / f'{bench.top}-{hashlib.sha256(identity.encode()).hexdigest()[:16]}'


def program_model(bench, layout, parameters):
    """Build or reuse the Verilator model for a program case; return its executable.

    compile_model compares the command, tools and every file the build read
    with the directory's inputs.sha256, so each distinct model compiles once
    and later records reuse it."""
    from scripts import run_sv_test
    artifacts.store().bind(layout.verify_dir)
    model = model_directory(bench, layout, parameters)
    sources, helpers, includes = run_sv_test.design(layout, bench, system_program=True)
    defines = run_sv_test.case_defines(bench.top, parameters)
    command = [os.environ.get('VERILATOR', 'verilator'), '--binary', '--timing', '--assert',
               *artifacts.MODEL_WARNINGS, '-Wno-WIDTH', '--timescale-override', '1ns/1ps',
               '--build-jobs', str(artifacts.verilator_jobs()), '--output-split-cfuncs', '2000',
               *artifacts.compiler_flags(),
               *run_sv_test.verilator_design(layout, bench.source, bench.top, parameters, includes,
                                             defines=defines),
               '--Mdir', str(model), '-o', 'simulate', *map(str, sources + helpers + [bench.source])]
    model.mkdir(parents=True, exist_ok=True)
    artifacts.compile_model(command, model.parent / f'{model.name}.compile.log')
    return model / 'simulate'


def run_program(bench, case, layout, output, *, max_cycles=None, action=None):
    """Run a case's Spike-compared program on a cached model.

    Each hart streams retirement records through compare_streams, then the
    RAM dump outside .unchecked is compared. With several harts, Spike steps
    each hart in RTL retirement order, and MemoryModel checks shared-RAM load
    values, SC outcomes and racing final bytes against store visibility.
    Tiles without retirement records compare final RAM only, inside the
    bench, through EXPECTED and EXPECTED_MASK. A boot-service application boots
    from the boot service ROM on both sides."""
    from verification import program_io
    from verification.memory_model import MemoryModel
    from verification.stream_compare import compare_streams
    from scripts import run_sv_test
    program = reference_program(case, layout)
    parameters, plusargs, image = prepare(bench, case, layout, output)
    work = Path(output).resolve() / 'inputs' / program['name']
    boot = None
    if program.get('kind', 'ram') == 'application':
        boot = run_sv_test.boot_rom(layout)
        parameters['BOOT_ROM_INIT_FILE'] = json.dumps(str(boot / 'boot_rom.mem'))
    shown = (f'stress seed {program["stress_seed"]} length {program["stress_length"]}'
             if 'stress_seed' in program else
             str(program['source'].relative_to(ROOT) if program['source'].is_relative_to(ROOT) else program['source']))
    label = f'{bench.top} case={case["name"]} program={shown}'
    simulate = program_model(bench, layout, model_parameters(bench, case, layout, parameters))
    instructions = case.get('max_instructions', 2_000_000)
    timeout = case.get('timeout', 900)
    limit = dcache.cycle_limit(case.get('max_cycles', 5_000_000), layout, explicit=max_cycles)
    command = [simulate, f'+IMAGE={image}',
               f'+MAX_CYCLES={limit}',
               *('+' + value for value in plusargs)]
    if bench.runner.get('finish_on_wfi'):
        command.append('+FINISH_ON_WFI')
    if bench.runner.get('accepts_latency'):
        command.append(f'+LATENCY={case.get("memory_latency", bench.memory_latency or 2)}')
    if bench.runner.get('cache_dump'):
        command.append(f'+CACHE_DUMP={work / "caches.csv"}')
    harts = 1 if bench.runner.get('program') == 'assembly' else layout.config.get('num_tiles', 1)
    errors = []
    # A bench that runs assembly programs observes its core directly and always writes the stream.
    if bench.runner.get('program') != 'assembly' and not streams_retirements(layout):
        program_io.run_reference(work, instructions, layout=layout)
        command += [f'+EXPECTED={work / "spike.hex"}', f'+EXPECTED_MASK={work / "spike.mask"}']
        _record(action, command, work)
        log = work / 'rtl.log'
        try:
            artifacts.execute(command, log, cwd=work, timeout=timeout)
            text = log.read_text()
            if not simulators.pass_seen(text):
                errors.append(f'no PASS marker; see {log}')
            else:
                artifacts.emit_bench_skips(text)
        except RuntimeError as error:
            mismatch = re.search(r'(?m)^.*RAM mismatch.*$', log.read_text()) if log.is_file() else None
            errors.append(mismatch[0].strip() if mismatch else str(error))
    else:
        model = None
        ram_image = None
        if harts > 1 or program.get('fill_word'):
            initial = b''.join(int(word, 16).to_bytes(4, 'little')
                               for word in (work / 'image.hex').read_text().split())
            if harts > 1:
                model = MemoryModel(initial, layout.memory['ram_base'], harts)
            if program.get('fill_word'):
                # Spike zeroes RAM beyond its input. Keep the upload payload
                # separate from the filled memory used by the simulator.
                ram_image = work / 'spike-ram.bin'
                ram_image.write_bytes(initial)
        command += ['+TRACE={trace}', f'+DUMP={work / "rtl.hex"}']
        reference = program_io.reference_command(work, instructions, layout=layout, harts=harts, rtl_input=True,
                                                 boot=boot, ram_image=ram_image)
        _record(action, command, work)
        try:
            compare_streams(command, reference, work, timeout=timeout, max_instructions=instructions,
                            harts=harts, observer=model)
        except RuntimeError as error:
            errors.append(str(error))
        # A failed simulator or Spike leaves no dump; its stream error explains why.
        dumps = [name for name in ('rtl.hex', 'spike.hex') if not (work / name).is_file()]
        if not dumps:
            # Racing stores can leave a final byte that differs from Spike's
            # retirement order; the memory model checks it only after a clean stream.
            if model is None or not errors:
                errors += program_io.compare_memory(work / 'rtl.hex', work / 'spike.hex', work / 'spike.mask',
                                                    layout=layout, model=model)
        elif not errors:
            errors.append('the bench wrote no RAM dump' if 'rtl.hex' in dumps else 'Spike wrote no RAM dump')
        if (work / 'stream.json').is_file():
            program_io.record_comparison(work, errors)
    artifacts.finish_case(work, passed=not errors)
    if errors:
        raise RuntimeError(f'{label}: {errors[0]}; see {Path(output) / "inputs" / program["name"]}')
    print(f'PASS {bench.top} case={case["name"]}', flush=True)


def _record(action, command, work):
    record = getattr(action, 'record', None)
    if isinstance(record, dict):
        record.setdefault('commands', []).append({'argv': list(map(str, command)), 'cwd': str(work)})
