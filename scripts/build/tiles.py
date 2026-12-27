"""Resolve a SoC's tiles and connect each core adapter to its cache components.

expand turns the [[tiles]] blocks of a SoC manifest into tile manifests below
build/tiles, so every later step reads one form.
SoC layout calls connect to check the interface bindings and collect source
files and integration macros, and integration_defines for the defines that the
selected cache entry points declare. An adapter with split instruction and data
ports requires both slots to bind compatible components.
"""
import hashlib
import json
from pathlib import Path
from scripts.build import manifests

ROOT = Path(__file__).resolve().parents[2]


def expand(config, owner):
    """Return config with its [[tiles]] blocks as tile and num_tiles, or as a tiles list of paths.

    config has absolute paths; owner is the SoC manifest that errors cite.
    """
    blocks = config.get('tiles')
    if not isinstance(blocks, list) or not any(isinstance(block, dict) for block in blocks):
        return config
    if 'tile' in config or 'num_tiles' in config:
        raise ValueError(f'{owner}: tiles replaces tile and num_tiles; remove them')
    paths = []
    for index, block in enumerate(blocks):
        count = block.get('count', 1)
        if type(count) is not int or count < 1:
            raise ValueError(f'{owner}: tiles[{index}].count must be a positive integer')
        paths += [str(_generate(block, f'{owner}: tiles[{index}]'))] * count
    config = {key: value for key, value in config.items() if key != 'tiles'}
    if len(set(paths)) == 1:
        return {**config, 'tile': paths[0], 'num_tiles': len(paths)}
    return {**config, 'tiles': paths}


def _generate(block, label):
    """Write one block's tile manifest, with a child manifest for each part that the block configures."""
    missing = {'core', 'instruction_cache', 'data_cache'} - block.keys()
    if missing:
        raise ValueError(f'{label}: missing keys: ' + ', '.join(sorted(missing)))
    tile = {}
    for key in ('core', 'instruction_cache', 'data_cache'):
        choice = block[key]
        settings = block.get('core_settings', {}) if key == 'core' else {}
        if isinstance(choice, dict):
            settings = choice.get('settings', {})
            choice = choice.get('component')
        if choice is False and key != 'core' and not isinstance(block[key], dict):
            tile[key] = False
            continue
        if not isinstance(choice, str) or not choice:
            raise ValueError(f'{label}.{key} must name a component manifest')
        if not Path(choice).is_file():
            raise ValueError(f'{label}.{key} names a missing manifest: {choice}')
        part = _component(choice, key, label)
        for name, value in settings.items():
            if not (name.isidentifier() and name.isascii()):
                raise ValueError(f'{label}.{key}: {name!r} is not a setting name')
            if any(type(item) not in (bool, int, str) for item in (value if isinstance(value, list) else [value])):
                raise ValueError(f'{label}.{key}: {name} must be a boolean, an integer, a string or an array of these')
        # A part that keeps its own values is used in place, so its builds are shared.
        defaults = {name: option['default'] for name, option in part.get('microarchitecture_options', {}).items()
                    if 'default' in option} | part.get('microarchitecture', {})
        settings = {name: value for name, value in sorted(settings.items())
                    if name not in defaults or json.dumps(defaults[name]) != json.dumps(value)}
        root = {'extends': choice}
        if key == 'core' and 'isa' in block and block['isa'] != part.get('isa'):
            root['isa'] = block['isa']
        if len(root) > 1 or settings:
            choice = _write(part['name'], Path(choice).name, root, microarchitecture=settings)
            _component(choice, key, label)
        tile[key] = str(choice)
    name = _component(tile['core'], 'core', label)['name']
    return _write(name, 'tile.toml', {'name': name, **tile})


def _component(path, key, label):
    """Load one part and check its settings, citing the block instead of a generated manifest."""
    from scripts.build.components import Components
    from scripts.build.isa import configuration
    try:
        record = Components().load(path)
        if key == 'core' and isinstance(record.get('uarch'), str):
            configuration(record, Path(path).parent / record['uarch'])
    except ValueError as error:
        raise ValueError(f'{label}.{key}: ' + str(error).removeprefix(f'{path}: ')) from error
    if not isinstance(record.get('name'), str):
        raise ValueError(f'{label}.{key}: {path} has no name')
    if key == 'core' and 'tile' not in record.get('entrypoints', {}):
        raise ValueError(f'{label}.core: {path} is not a core; it has no tile entry point')
    return record


def _write(name, filename, root, **tables):
    """Write a manifest in a directory named by its content, so equal choices share one file."""
    def toml(values):
        return ''.join(f'{key} = {json.dumps(value, ensure_ascii=False)}\n' for key, value in values.items())

    text = '# Generated from the [[tiles]] blocks of a SoC manifest.\n' + toml(root)
    text += ''.join(f'\n[{table}]\n{toml(values)}' for table, values in tables.items() if values)
    digest = hashlib.sha256(text.encode()).hexdigest()[:10]
    return manifests.write_changed(ROOT / 'build/tiles' / f'{name}-{digest}' / filename, text)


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
            layout._add(dependency, layout.components.records[dependency])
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
