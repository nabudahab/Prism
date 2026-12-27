"""Give framework tests editable SoC manifests and resolve their declared paths.

Callers use roles from tests/inputs.toml to find inputs. Temporary
checkouts can edit their own SoC manifests and memory maps while sharing
the remaining sources.
"""
import json
import shutil
from pathlib import Path
import tomllib

from scripts.build import manifests, tiles

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / 'tests/inputs.toml'


def fixture_path(role, *, root=None, section='configurations'):
    """Resolve a test input role, or its editable copy in a temporary checkout."""
    paths = tomllib.loads(FIXTURES.read_text())[section]
    path = (FIXTURES.parent / paths[role]).resolve()
    if root is not None and Path(root) != ROOT:
        return Path(root) / 'configs' / path.name
    return path


def fixture_input(role, *keys, root=None):
    """Read a test SoC path relative to the manifest that declares it."""
    path = fixture_path(role, root=root)
    data, _ = manifests.load_inherited(path, manifests.SOC, manifests.SOC_PATHS, ('peripherals',))
    data = tiles.expand(data, path)
    for key in keys:
        data = data[key]
    return Path(data)


def fixture_tile(role, key=None):
    tile = fixture_input(role, 'tile')
    if key is None:
        return tile
    return (tile.parent / tomllib.loads(tile.read_text())[key]).resolve()


def fixture_board():
    return tomllib.loads(fixture_path('board').read_text())['board']['platform']


def fixture_platform():
    from scripts.build.platforms import platform_path
    return platform_path(fixture_board())


def fixture_cable_options():
    """openFPGALoader's cable arguments for the fixture board."""
    from scripts.build.platforms import platform_defaults
    cable = platform_defaults(fixture_board())['openfpgaloader_cable']
    return ['--cable', cable] if cable else []


def fixture_bridge():
    path = fixture_path('bridged_pair')
    record = next(iter(tomllib.loads(path.read_text())['uart_bridges'].values()))
    return (path.parent / record['component']).resolve()


def soc_config(value, root=None):
    """Resolve a test SoC role, manifest name or path."""
    if Path(value).suffix == '.toml' or '/' in str(value):
        return (Path(root or ROOT) / value).resolve()
    paths = tomllib.loads(FIXTURES.read_text())['configurations']
    if value in paths:
        return fixture_path(value, root=root)
    checkout = Path(root or ROOT)
    candidate = checkout / 'configs' / (value + '.toml')
    if candidate.is_file():
        return candidate
    return checkout / 'verification/configs' / candidate.name


def link_boot(root):
    """Share the boot service sources that relocated SoC manifests name as ../boot/."""
    boot = Path(root) / 'boot'
    boot.parent.mkdir(parents=True, exist_ok=True)
    if not boot.exists():
        boot.symlink_to(ROOT / 'boot', target_is_directory=True)


def parked_soc(name, directory, root=None):
    """Write a child of a test SoC whose ROM image comes from the simulation (boot_service = false)."""
    path = Path(directory) / f'{Path(name).stem}-parked.toml'
    path.write_text(f'extends = {json.dumps(str(soc_config(name, root)))}\nboot_service = false\n')
    return str(path)


def supplied_configs():
    return sorted(path for directory in ('configs', 'verification/configs')
                  for path in (ROOT / directory).glob('*.toml'))


def copy_configs(root):
    """Populate a temporary checkout's configs with editable SoC manifests."""
    root = Path(root)
    link_boot(root)
    (root / 'configs').mkdir(parents=True, exist_ok=True)
    # Expand relative paths at their source before rebasing the flattened map.
    for source in [fixture_path('scalar'), *supplied_configs()]:
        if 'socs' in tomllib.loads(source.read_text()):
            continue
        text = soc_text(source, expand=False).replace(str(ROOT) + '/', '../')
        (root / 'configs' / source.name).write_text(text)


def copy_sources(root):
    """Keep the mutable memory map local while sharing the remaining source trees."""
    link_boot(root)
    destination = Path(root) / 'source'
    destination.mkdir(parents=True)
    for source in (ROOT / 'source').iterdir():
        if source.name == 'soc':
            shutil.copytree(source, destination / source.name)
        else:
            (destination / source.name).symlink_to(source, target_is_directory=source.is_dir())


def _toml(value):
    if isinstance(value, bool):
        return 'true' if value else 'false'
    if isinstance(value, (int, float)):
        return repr(value)
    if isinstance(value, str):
        return json.dumps(value)
    if isinstance(value, list):
        return '[' + ', '.join(map(_toml, value)) + ']'
    return '{ ' + ', '.join(f'{key} = {_toml(item)}' for key, item in value.items()) + ' }' if value else '{}'


def soc_text(path, *, expand=True):
    """Return a SoC manifest as standalone text with absolute paths and its extends chain merged.

    expand writes [[tiles]] blocks as tile and num_tiles or a tiles list."""
    data, _ = manifests.load_inherited(path, manifests.SOC, manifests.SOC_PATHS, ('peripherals',))
    if expand:
        data = tiles.expand(data, path)
    lines = [f'{key} = {_toml(value)}' for key, value in data.items() if not isinstance(value, dict)]
    for key, value in data.items():
        if key == 'peripherals':
            for name, device in value.items():
                lines += ['', f'[peripherals.{name}]', *(f'{field} = {_toml(item)}' for field, item in device.items())]
        elif isinstance(value, dict):
            lines += ['', f'[{key}]', *(f'{field} = {_toml(item)}' for field, item in value.items())]
    return '\n'.join(lines) + '\n'
