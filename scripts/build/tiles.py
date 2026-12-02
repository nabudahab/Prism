"""Resolve a tile manifest and connect its core adapter to its cache components.

SoC layout calls connect to check the interface bindings and collect source
files and integration macros, and integration_defines for the defines that the
selected cache entry points declare. An adapter with split instruction and data
ports requires both slots to bind compatible components.
"""
from pathlib import Path
from scripts.build import manifests


def load(path):
    path = Path(path).resolve()
    data = manifests.load(path, manifests.TILE)
    required = {'name', 'core', 'instruction_cache', 'data_cache'}
    if not required <= data.keys():
        raise ValueError(f'{path}: missing tile keys: ' + ', '.join(sorted(required - data.keys())))
    if any(not isinstance(data[key], str) or not data[key] for key in ('name', 'core')):
        raise ValueError(f'{path}: name and core must be nonempty strings')
    for key in ('instruction_cache', 'data_cache'):
        if data[key] is not False and (not isinstance(data[key], str) or not data[key]):
            raise ValueError(f'{path}: {key} must be a component path or false')
    return data, (path.parent / data['core']).resolve()


def has_cache_ports(core):
    """Whether the core exposes separate instruction and data channels."""
    return {'instruction', 'data'} <= core.get('interfaces', {}).keys()


def connect(layout):
    """Validate core/cache contracts and return selected module defines."""
    layout.cache_components = {}
    defines = ''
    native = layout.core.get('interfaces', {})
    # A native adapter that already terminates at the fabric can be used without
    # caches; adding caches requires explicit core-side contracts on that adapter.
    if not has_cache_ports(layout.core):
        if any(layout.tile[key] is not False for key in ('instruction_cache', 'data_cache')):
            raise ValueError(f'{layout.core_path}: cache components require instruction/data core-side interfaces')
        layout.tile_checks = {'cache_boundary': False}
        layout.core['cacheless'] = True
        return defines
    for channel, macro in (('instruction', 'PRISM_ICACHE_MODULE'), ('data', 'PRISM_DCACHE_MODULE')):
        key = channel + '_cache'
        reference = layout.tile[key]
        if reference is False:
            raise ValueError(f'{layout.tile_path}: {key} must name a component for the core-side {channel} interface')
        path = (layout.tile_path.parent / reference).resolve()
        component = layout.components.load(path)
        interfaces = component.get('interfaces', {})
        if interfaces.get(channel) != native[channel]:
            raise ValueError(f'{layout.tile_path}: {key} {path} has an incompatible {channel} interface')
        if interfaces.get('fabric') != native.get('cache'):
            raise ValueError(f'{layout.tile_path}: {key} {path} has an incompatible fabric interface')
        # The core adapter must connect the data cache's coherent bus port.
        if channel == 'data' and 'coherent' in interfaces and interfaces['coherent'] != native.get('coherent'):
            raise ValueError(f'{layout.tile_path}: {key} {path} has a coherent port that {layout.core_path} cannot connect')
        entry = layout.components.entry(path, key)
        layout.cache_components[channel] = (path, key, component)
        defines += f"`define {macro} {entry['top']}\n"
        allocates_lines = component.get('capabilities', {}).get('allocates_lines', True)
        if type(allocates_lines) is not bool:
            raise ValueError(f'{path}: capabilities.allocates_lines must be boolean')
        if allocates_lines:
            defines += f'`define PRISM_HAS_{"ICACHE" if channel == "instruction" else "DCACHE"}\n'
        for dependency in layout.components.closure(path):
            layout._add(dependency.parent, layout.components.records[dependency])
    data_path, _, data = layout.cache_components['data']
    layout.tile_checks = layout._verification(data_path, data)
    instruction_path, _, instruction = layout.cache_components['instruction']
    instruction_checks = layout._verification(instruction_path, instruction)
    # The combined timing audit requires registered paths on both channels.
    layout.tile_checks['cache_boundary'] &= instruction_checks['cache_boundary']
    layout.core['cacheless'] = all(cache.get('capabilities', {}).get('allocates_lines', True) is False
                                   for _, _, cache in layout.cache_components.values())
    layout.core['unit_tests'] = list(dict.fromkeys([*layout.core.get('unit_tests', []),
        *(test for _, _, cache in layout.cache_components.values() for test in cache.get('unit_tests', []))]))
    return defines


def integration_defines(layout):
    """Defines that the selected cache entry points declare, once each.

    A component with both cache entry points contributes only the defines of the
    entry point the tile selects, because each define names that entry point's RTL.
    """
    return list(dict.fromkeys(define for _, entry, cache in layout.cache_components.values()
                              for define in cache['entrypoints'][entry].get('integration', {}).get('defines', [])))


def sources(layout):
    return list(dict.fromkeys(source for path, entry, _ in layout.cache_components.values()
                              for source in layout.components.sources(path, entry)))
