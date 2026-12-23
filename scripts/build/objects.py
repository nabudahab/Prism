"""Identify manifests and load testbench descriptions for Make actions.

design() classifies a manifest by its schema as a component, SoC or system,
following extends to the first file that settles the kind. Bench descriptions
use source paths relative to their own file and own elaboration parameters and
modeled-memory conditions.
"""
from dataclasses import dataclass, field
from pathlib import Path
import re
from scripts.build import manifests

# Keys that only one manifest kind declares.
COMPONENT_KEYS = {'entrypoints', 'system_clock', 'memory_primitives'}
SYSTEM_KEYS = {'socs', 'clocks', 'nets', 'uart_bridges', 'board', 'comparative'}
SOC_KEYS = {'tile', 'tiles', 'fabric', 'memory', 'assembly', 'components', 'peripherals', 'boot_service',
            'target_clock_mhz', 'num_tiles'}


@dataclass(frozen=True)
class Design:
    path: Path
    kind: str


def design(path):
    """Return the manifest's kind, after validating it against that kind's schema."""
    path = Path(path).expanduser().resolve()
    if not path.is_file():
        raise ValueError(f'{path}: file does not exist')
    if path.suffix != '.toml':
        raise ValueError(f'{path}: select a component, SoC or system TOML manifest')
    probe, seen = path, set()
    while True:
        data = manifests.read(probe)
        if data.keys() & COMPONENT_KEYS:
            kind = 'component'
            break
        if data.keys() & SYSTEM_KEYS:
            kind = 'system'
            break
        if data.keys() & SOC_KEYS:
            kind = 'soc'
            break
        parent = data.get('extends')
        if not isinstance(parent, str) or probe in seen:
            raise ValueError(f'{path}: not a component, SoC or system manifest; see docs/manifests.md')
        seen.add(probe)
        probe = (probe.parent / parent).resolve()
        if not probe.is_file():
            raise ValueError(f'{path}: extends names a missing manifest: {probe}')
    if kind == 'component':
        manifests.validate(data, manifests.COMPONENT, path)
    elif kind == 'soc':
        manifests.load_inherited(path, manifests.SOC, manifests.SOC_PATHS, ('peripherals',))
    return Design(path, kind)


@dataclass(frozen=True)
class Bench:
    source: Path
    parameters: dict = field(default_factory=dict)
    memory_latency: int | None = None
    manifest: Path | None = None
    top: str | None = None

    cases: tuple = ()
    case_name: str | None = None
    runner: dict = field(default_factory=dict)

    def validate_parameters(self):
        """Check names, value types and SoC-owned parameters before any tool runs.

        Verilator elaboration (lint, Verilator simulation and the Xsim preflight)
        rejects a name that is not an overridable parameter of the selected top.
        """
        for name, value in self.parameters.items():
            if not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', name):
                raise ValueError(f'{self.manifest}: parameter name {name!r} is not an SV identifier')
            if type(value) not in (str, int):
                raise ValueError(f'{self.manifest}: parameter {name} requires an integer or SV-literal string')
            if name in ('EXTENSIONS', 'NUM_HARTS'):
                raise ValueError(f'{self.manifest}: {name} belongs to the selected SoC/core')


def included_cases(path, include):
    """Return the case records of the files that include names, in order.

    Each file holds only [[cases]]. Its matrices expand first, so an axis can
    supply a whole path. Program sources and memory maps stay relative to the
    file that declares them."""
    from scripts.build.bench_cases import expand_matrix
    if isinstance(include, str):
        include = [include]
    if not isinstance(include, list) or any(not isinstance(name, str) or not name for name in include):
        raise ValueError(f'{path}: include must name a case file or list case files')
    records = []
    for name in include:
        shared = (path.parent / name).resolve()
        if not shared.is_file():
            raise ValueError(f'{path}: include names a missing case file: {shared}')
        data = manifests.read(shared)
        manifests.validate(data, manifests.BENCH_CASES, shared)
        if not data.get('cases'):
            raise ValueError(f'{shared}: an included case file needs [[cases]] records')
        for record in [variant for record in data['cases'] for variant in expand_matrix(record, shared)]:
            record = dict(record)
            if isinstance(record.get('memory'), str):
                record['memory'] = str((shared.parent / record['memory']).resolve())
            programs = []
            for program in record.get('programs', []):
                program = dict(program)
                if isinstance(program.get('source'), str):
                    program['source'] = str((shared.parent / program['source']).resolve())
                programs.append(program)
            if programs:
                record['programs'] = programs
            records.append(record)
    return records


def bench(path, layout):
    def module(source, requested=None):
        top = requested or source.stem
        declared = re.findall(r'\bmodule\s+(?:(?:automatic|static)\s+)?([A-Za-z_][A-Za-z0-9_]*)', source.read_text())
        if not isinstance(top, str) or not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', top) or top not in declared:
            raise ValueError(f'BENCH={source}: module {top!r} is not declared; set top in a bench description '
                             'when the module name differs from the filename')
        return top

    path = Path(path).expanduser()
    if path.suffix == '.sv':
        if path.parent != Path('.') and not path.is_file():
            raise ValueError(f'BENCH={path}: source file does not exist')
        if path.is_file():
            source = path.resolve()
        else:
            source = layout.root / 'testbench/soc/system_tb.sv' if path == Path('system.sv') else layout.resolve(path)
        if not source.stem.endswith('_tb') and not path.is_file():
            source = layout.bench(source.stem + '_tb.sv')
        return Bench(source, top=module(source))
    if path.suffix != '.toml' or not path.is_file():
        raise ValueError(f'BENCH={path}: select an SV bench or bench-description TOML')
    path = path.resolve()
    data = manifests.read(path)
    manifests.validate(data, manifests.BENCH, path)
    if not isinstance(data.get('source'), str):
        raise ValueError(f'BENCH={path}: expected source and optional name, top, parameters, memory_latency')
    source = (path.parent / data['source']).resolve()
    if source.suffix != '.sv' or not source.is_file():
        raise ValueError(f'BENCH={path}: source must name an existing SV testbench: {source}')
    if not isinstance(data.get('parameters', {}), dict):
        raise ValueError(f'BENCH={path}: parameters must be a table')
    if 'memory_latency' in data and (type(data['memory_latency']) is not int or data['memory_latency'] < 1):
        raise ValueError(f'BENCH={path}: memory_latency must be a positive integer')
    adjacent = source.with_suffix('.toml')
    inherited = manifests.read(adjacent).get('runner', {}) if adjacent != path and adjacent.is_file() else {}
    runner = {**inherited, **data.get('runner', {})}
    helper_root = path.parent if 'helpers' in data.get('runner', {}) else adjacent.parent
    for flag in ('default_assembly', 'accepts_latency', 'finish_on_wfi', 'cache_dump', 'integration_suite', 'optimize'):
        if flag in runner and type(runner[flag]) is not bool:
            raise ValueError(f'{path}: runner.{flag} must be true or false')
    if 'program' in runner and runner['program'] not in ('assembly', 'c'):
        raise ValueError(f'{path}: runner.program must be assembly or c')
    if runner.get('default_assembly') and runner.get('program') != 'assembly':
        raise ValueError(f'{path}: runner.default_assembly requires runner.program = "assembly"')
    if 'gls_scope' in runner and runner['gls_scope'] not in ('core', 'tile', 'soc'):
        raise ValueError(f'{path}: runner.gls_scope must be core, tile or soc')
    if 'memory_latency' in data and not runner.get('accepts_latency'):
        raise ValueError(f'{path}: memory_latency requires runner.accepts_latency')
    supported = runner.get('external_memory_cases', [])
    if not isinstance(supported, list) or any(not isinstance(case, str) for case in supported):
        raise ValueError(f'{path}: runner.external_memory_cases must be an array of case selectors')
    helpers = runner.get('helpers', [])
    if not isinstance(helpers, list) or any(not isinstance(item, str) or not item for item in helpers):
        raise ValueError(f'{path}: runner.helpers must be an array of source paths')
    helpers = [(helper_root / helper).resolve() for helper in helpers]
    if any(not helper.is_file() for helper in helpers):
        raise ValueError(f'{path}: runner.helpers must name existing sources')
    if 'report' in runner:
        report = runner['report']
        if any(not isinstance(report.get(key), str) or not report[key]
               for key in ('required_text', 'line_prefix', 'title')):
            raise ValueError(f'{path}: runner.report requires required_text, line_prefix and title strings')
    selected = Bench(source, data.get('parameters', {}), data.get('memory_latency'),
                     path, module(source, data.get('top')), runner={**runner, 'helpers': helpers})
    selected.validate_parameters()
    records = [*data.get('cases', []), *included_cases(path, data.get('include', []))]
    if records:
        data['cases'] = records
    if 'cases' in data:
        from scripts.build.bench_cases import load_cases
        from dataclasses import replace
        cases = load_cases(data['cases'], selected)
        if 'case' in data and (not isinstance(data['case'], str) or
                               data['case'] not in {case['name'] for case in cases}):
            raise ValueError(f'{path}: case must name one of the cases records')
        selected = replace(selected, cases=tuple(cases), case_name=data.get('case'))
    elif 'case' in data:
        raise ValueError(f'{path}: case requires cases records')
    return selected


def simulation_bench(path, layout):
    """Load the adjoining case table for a named simulation bench."""
    path = Path(path)
    if not path.suffix:
        path = Path(path.name + '.sv')
    selected = bench(path, layout)
    description = selected.source.with_suffix('.toml')
    if selected.manifest is None and description.is_file():
        return bench(description, layout)
    return selected
