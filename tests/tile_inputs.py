"""Write temporary tile and test SoC manifests for cache substitution tests.

The tests can supply a cache or let the helper find a transport that matches
the core interfaces. The returned path is the test SoC manifest.
"""
import json
from pathlib import Path
from scripts.build import manifests
from tests.soc_inputs import soc_config, soc_text

ROOT = Path(__file__).resolve().parents[1]


def transport_for(core, channel):
    """Find a supplied test transport by its declared interfaces and allocation policy."""
    data, _ = manifests.load_inherited(core, manifests.COMPONENT, ())
    ports = data.get('interfaces', {})
    # A core with an integrated cache path can omit the split cache interfaces.
    if not {'instruction', 'data'} <= ports.keys():
        return False
    for path in sorted((ROOT / 'source/caches').glob('*/component.toml')):
        cache, _ = manifests.load_inherited(path, manifests.COMPONENT, ())
        interfaces = cache.get('interfaces', {})
        if (cache.get('capabilities', {}).get('allocates_lines') is False and
                channel + '_cache' in cache.get('entrypoints', {}) and
                interfaces.get(channel) == ports[channel] and interfaces.get('fabric') == ports.get('cache')):
            return path
    raise ValueError(f'{core}: fixture needs a transport for the {channel} contract')


def tile_soc(directory, core, *, instruction_cache=None, data_cache=None, soc='scalar'):
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, exist_ok=True)
    tile = directory / 'tile.toml'
    core = Path(core).resolve()
    values = {'core': core,
              'instruction_cache': transport_for(core, 'instruction') if instruction_cache is None else instruction_cache,
              'data_cache': transport_for(core, 'data') if data_cache is None else data_cache}
    text = 'name = "tile_test"\n'
    for key, value in values.items():
        text += f'{key} = ' + ('false' if value is False else json.dumps(str(Path(value).resolve()))) + '\n'
    tile.write_text(text)
    # Flatten the source SoC before replacing its tile so its other paths
    # still resolve from the temporary directory.
    original = soc_text(soc_config(soc))
    import re
    text, count = re.subn(r'^tile = .*$', 'tile = ' + json.dumps(str(tile)), original, flags=re.M)
    assert count == 1, 'SoC fixture must replace exactly one tile reference'
    config = directory / 'soc.toml'
    config.write_text(text)
    return config
