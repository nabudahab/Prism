"""Inventory module benches and declared SoC case coverage for make sim.

A module is covered when a bench named <module>_tb or a bench declared in its
component manifest's covered_by table is among the benches that the SoC suite
reaches. Generated tile-cluster wrappers are covered by the SoC integration
benches. A system's inventory combines its SoCs' suites with its own benches. A
part is covered when an applicable SoC case names it through covers or
covers_interfaces tags. Both checks read names and tags, not run results, so a
warning marks a missing bench or declaration, not an unexercised part.
Verilator's elaborated cells exclude inactive generate branches and unused
source modules. Warnings are advisory.
"""
import os
import json
from pathlib import Path
import re
import xml.etree.ElementTree as ET

from scripts.build import artifacts
from scripts.build.components import Components

ROOT = Path(__file__).resolve().parents[2]


def component_closure(layout):
    """Resolve only selected entry points, including their dependency overrides."""
    roots = [(layout.assembly_path, 'soc'), (layout.fabric_path, 'fabric')]
    tiles = layout.tiles if getattr(layout, 'multitile', False) else [layout]
    for tile in tiles:
        roots.append((tile.core_path, 'tile'))
        roots.extend((path, entry) for path, entry, _ in tile.cache_components.values())
    roots.extend((path, entry) for path, entry, _ in layout.soc_components.values())
    roots.extend((device['path'], 'peripheral') for device in layout.peripherals)
    return dependency_closure(roots)


def dependency_closure(roots):
    components = Components()
    ordered = []

    def visit(path, entry=None):
        path = Path(path).resolve()
        record = components.load(path)
        description = record.get('entrypoints', {}).get(entry, {})
        for dependency in description.get('dependencies', record.get('dependencies', [])):
            visit(path.parent / dependency)
        if path not in ordered:
            ordered.append(path)

    for path, entry in roots:
        visit(path, entry)
    return components, ordered


def tile_closure(layout):
    """Resolve one tile's core, caches and their dependencies."""
    return dependency_closure([(layout.core_path, 'tile'),
                               *[(path, entry) for path, entry, _ in layout.cache_components.values()]])


def tile_benches(layout):
    """Dependency-first benches that run in this tile's ISA and cache context."""
    from scripts.build.component_tests import tile_unit_tests
    components, paths = tile_closure(layout)
    return list(dict.fromkeys(name for path in paths for name in tile_unit_tests(components.records[path])))


def reachable_benches(layout):
    from scripts.build.component_tests import find_bench
    components, paths = component_closure(layout)
    benches = set()
    tiles = layout.tiles if getattr(layout, 'multitile', False) else [layout]
    for tile in tiles:
        benches.update(tile.bench(name + '.sv').resolve() for name in tile_benches(tile))
    for path in paths:
        record = components.records[path]
        for name in record.get('unit_tests', []):
            benches.add(find_bench(components, path, name).resolve())
    from scripts.build.bench_cases import integration_benches
    benches.update(bench.source for bench in integration_benches(layout))
    return benches


def elaborated_modules(xml):
    """Return original module names and declaration paths for instantiated cells."""
    root = ET.parse(xml).getroot()
    files = {node.get('id'): Path(node.get('filename')).resolve() for node in root.findall('./files/file')}
    modules = {node.get('name'): node for node in root.findall('./netlist/module')}
    used = {cell.get('submodname') for cell in root.findall('.//cell')}
    result = set()
    for name in used:
        node = modules.get(name)
        if node is None:
            continue
        source = files.get(node.get('loc', '').split(',')[0])
        if source is not None:
            result.add((node.get('origName', name), source))
    return sorted(result, key=lambda item: (str(item[1]), item[0]))


def covered_modules(layout):
    """Map modules declared in component covered_by tables to their enclosing benches."""
    components, paths = component_closure(layout)
    covered = {}
    records = [components.records[path] for path in paths]
    wrapper = getattr(layout, 'wrapper_path', None)
    if wrapper is not None:
        records.append(components.load(wrapper))
    for record in records:
        for module, bench in record.get('covered_by', {}).items():
            covered.setdefault(module, set()).add(bench)
    cluster_modules = getattr(layout, 'cluster_modules', ())
    if cluster_modules:
        from scripts.build.bench_cases import integration_benches
        soc_benches = {bench.source.stem for bench in integration_benches(layout)}
        for module in cluster_modules:
            covered.setdefault(module, set()).update(soc_benches)
    return covered


def module_warnings(modules, benches, covered_by=None):
    names = {path.stem for path in benches}
    covered = covered_by or {}
    warnings = []
    thirdparty = {}
    for name, source in modules:
        shown = source.relative_to(ROOT) if source.is_relative_to(ROOT) else source
        if name + '_tb' in names or (set(covered.get(name, ())) & names):
            continue
        # vendor.py copies each pinned upstream tree into generated/vendor/<core name>/. A system
        # writes its renamed copies into generated/sim/vendor/<core name>/.
        parts = source.parts
        upstream = next((parts[i + 1] for i in range(1, len(parts) - 2)
                         if parts[i] == 'vendor' and 'generated' in parts[max(i - 2, 0):i]), None)
        # generator.py keeps each generated component in build/upstream/<component name>-<pin key>/.
        generated = ROOT / 'build/upstream'
        if upstream is None and source.is_relative_to(generated):
            upstream = source.relative_to(generated).parts[0].rpartition('-')[0]
        if upstream is not None:
            thirdparty.setdefault(upstream, set()).add(name)
        else:
            warnings.append(f'WARN no dedicated bench for module {name} ({shown})')
    for core, names in sorted(thirdparty.items()):
        warnings.append(f'WARN no dedicated benches for pinned third-party modules ({core}; {len(names)} modules)')
    return warnings


def soc_case_warnings(layout):
    from scripts.build.bench_cases import applicable, integration_benches
    from scripts.build.bench_bindings import roles
    selected = roles(layout)
    covered = set()
    covered_devices = set()
    for description in integration_benches(layout):
        for case in description.cases:
            if applicable(case, layout):
                tags = set(case.get('covers', []))
                covered.update(tags)
                covered_devices.update(selected[tag]['name'] for tag in tags & selected.keys())
                for device in layout.peripherals:
                    interface = device['data'].get('interfaces', {}).get('software')
                    if interface in case.get('covers_interfaces', []):
                        covered_devices.add(device['name'])
    warnings = [f'WARN no applicable SoC case declares coverage of {device["name"]}' for device in layout.peripherals
                if device['name'] not in covered_devices]
    features = [(role, role) for role in layout.soc_components]
    features += [('fabric ' + layout.fabric['name'], 'fabric')]
    if 'coherent' in layout.fabric.get('interfaces', {}):
        features.append(('coherent fabric', 'coherent'))
    if getattr(layout, 'bus_masters', []):
        features.append(('fabric master ports', 'fabric_masters'))
    tiles = layout.tiles if getattr(layout, 'multitile', False) else [layout]
    features += [(f'tile {index} ({tile.tile["name"]})', 'tile') for index, tile in enumerate(tiles)]
    return warnings + [f'WARN no applicable SoC case declares coverage of {name}'
                       for name, feature in features if feature not in covered]


def canonical_modules(layout, modules):
    """Map isolated tile clones back to the source modules their benches test."""
    origins = {}
    from scripts.build.isolation import TOKEN
    files = list(layout.files)
    if getattr(layout, 'multitile', False):
        for tile in layout.tiles:
            files.extend(tile.files)
    for path in dict.fromkeys(files):
        if path.suffix not in ('.sv', '.v'):
            continue
        clean = TOKEN.sub(lambda match: ' ' if match[0].startswith(('//', '/*', '"')) else match[0],
                          path.read_text())
        for name in re.findall(r'\bmodule\s+(?:automatic\s+|static\s+)?([A-Za-z_][A-Za-z0-9_$]*)', clean):
            origins.setdefault(name, path)
    result = set()
    for name, source in modules:
        original = re.sub(r'^prism_slot[0-9]+_', '', name)
        result.add((original, origins.get(original, source)))
    return sorted(result, key=lambda item: (str(item[1]), item[0]))


def write_modules(modules, output):
    path = output / 'modules.txt'
    lines = [f'{name} ({source.relative_to(ROOT) if source.is_relative_to(ROOT) else source})'
             for name, source in modules]
    path.write_text('\n'.join(lines) + '\n')
    print(f'Inventory: {len(modules)} elaborated module(s); {path}', flush=True)


def report(layout, output):
    """Elaborate the flat production SoC top without C++ generation or simulation."""
    output = Path(output)
    output.mkdir(parents=True, exist_ok=True)
    xml = output / 'hierarchy.xml'
    command = [os.environ.get('VERILATOR', 'verilator'), '--xml-only', '--xml-output', str(xml),
               '--timing', *artifacts.MODEL_WARNINGS, *layout.verilator_flags(), '--top-module', layout.synthesis_top('soc'),
               *map(str, layout.synthesis_sources('soc'))]
    try:
        artifacts.execute(command, output / 'elaborate.log', timeout=300)
        modules = elaborated_modules(xml)
        write_modules(modules, output)
        warnings = module_warnings(canonical_modules(layout, modules), reachable_benches(layout),
                                   covered_modules(layout))
    except (OSError, RuntimeError, ET.ParseError) as error:
        warnings = [f'WARN module inventory unavailable for {layout.config_path}: {error}']
    warnings += soc_case_warnings(layout)
    for warning in warnings:
        print(warning, flush=True)
    print(f'WARN inventory: {len(warnings)} warning(s)', flush=True)
    (output / 'warnings.txt').write_text('\n'.join(warnings) + f'\nWARN inventory: {len(warnings)} warning(s)\n')
    return warnings


def report_system(selected, output):
    """Include generated system wrappers and bridge modules in the inventory."""
    output = Path(output)
    output.mkdir(parents=True, exist_ok=True)
    xml = output / 'hierarchy.xml'
    command = [os.environ.get('VERILATOR', 'verilator'), '--xml-only', '--xml-output', str(xml),
               '--timing', *artifacts.MODEL_WARNINGS, '--top-module', 'prism_system',
               *selected.verilator_flags(), *map(str, selected.sources)]
    try:
        artifacts.execute(command, output / 'elaborate.log', timeout=300)
        records = json.loads((selected.generated / 'manifest.json').read_text())['socs']
        reverse = {renamed: (record['name'], original) for record in records
                   for original, renamed in record['namespace'].items()}
        modules = []
        benches = {ROOT / 'testbench/system/prism_system_tb.sv'}
        covered = {}
        for layout in selected.layouts.values():
            benches.update(reachable_benches(layout))
            for module, enclosing in covered_modules(layout).items():
                covered.setdefault(module, set()).update(enclosing)
        from scripts.build.component_tests import find_bench
        components = Components()
        for bridge in selected.uart_bridges.values():
            manifest = bridge['manifest']
            record = components.load(manifest)
            benches.update(find_bench(components, manifest, name) for name in record.get('unit_tests', []))
        elaborated = elaborated_modules(xml)
        write_modules(elaborated, output)
        by_owner = {}
        for name, source in elaborated:
            # Upstream, bridge and top modules keep their names, so reverse omits them.
            if name in reverse:
                owner, original = reverse[name]
                by_owner.setdefault(owner, []).append((original, source))
            else:
                modules.append((name, source))
        for owner, instances in by_owner.items():
            modules.extend(canonical_modules(selected.layouts[owner], instances))
        warnings = module_warnings(sorted(set(modules)), benches, covered)
    except (OSError, RuntimeError, ET.ParseError) as error:
        warnings = [f'WARN module inventory unavailable for prism_system: {error}']
    for warning in warnings:
        print(warning, flush=True)
    print(f'WARN inventory: {len(warnings)} warning(s)', flush=True)
    (output / 'warnings.txt').write_text('\n'.join(warnings) + f'\nWARN inventory: {len(warnings)} warning(s)\n')
    return warnings
