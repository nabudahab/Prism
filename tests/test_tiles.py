"""Check tile component selection, [[tiles]] blocks and cache interface compatibility."""

import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import tomllib
import unittest
import xml.etree.ElementTree as ET

from scripts.build import manifests, tiles
from scripts.build.artifacts import MODEL_WARNINGS
from scripts.build.layout import Layout
from scripts.build.vendor import missing_checkout
from tests.soc_inputs import fixture_path, fixture_tile, soc_text
from tests.tile_inputs import tile_soc, transport_for

ROOT = Path(__file__).resolve().parents[1]
TILES = sorted((ROOT / 'source/core_tiles').glob('*/tile.toml'))
CACHES = sorted((ROOT / 'source/caches').glob('*/component.toml'))


def cache_with(entry, *, allocates):
    for path in CACHES:
        data, _ = manifests.load_inherited(path, manifests.COMPONENT, ())
        if entry in data.get('entrypoints', {}) and data.get('capabilities', {}).get('allocates_lines', True) is allocates:
            return path
    raise unittest.SkipTest(f'No supplied {entry} sample with allocates_lines={allocates}')


@unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
class TileTests(unittest.TestCase):
    """Verify tile manifest bindings and compatibility with each cache interface."""

    def test_supplied_tiles_use_declared_cache_entrypoints(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for tile in TILES:
                declaration = manifests.load(tile, manifests.TILE)
                core = tile.parent / declaration['core']
                if missing_checkout(core, manifests.load_inherited(core, manifests.COMPONENT, ())[0]):
                    continue
                with self.subTest(tile=tile):
                    caches = {key: tile.parent / declaration[key] if declaration[key] else False
                              for key in ('instruction_cache', 'data_cache')}
                    config = tile_soc(root / declaration['name'], core, **caches)
                    layout = Layout(config, build_root=config.parent / 'build')
                    xml = config.parent / 'tile.xml'
                    result = subprocess.run(['verilator', '--xml-only', '--xml-output', str(xml),
                        '--timing', *MODEL_WARNINGS, '-DSYNTHESIS',
                        *layout.verilator_flags(), '--top-module', layout.synthesis_top('tile'),
                        *map(str, layout.synthesis_sources('tile'))], capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    names = {node.get('origName') for node in ET.parse(xml).findall('./netlist/module')}
                    for entry, cache in caches.items():
                        if cache:
                            component, _ = manifests.load_inherited(cache, manifests.COMPONENT, ())
                            self.assertIn(component['entrypoints'][entry]['top'], names)
                    self.assertEqual(layout.software_target['core'], layout.core['name'])

    def test_transport_that_declares_only_interfaces_elaborates(self):
        # Wrappers without parameters stand for a transport from elsewhere.
        with tempfile.TemporaryDirectory() as directory:
            for tile in TILES:
                core = tile.parent / manifests.load(tile, manifests.TILE)['core']
                data, _ = manifests.load_inherited(core, manifests.COMPONENT, ())
                if not {'instruction', 'data'} <= data['interfaces'].keys() or missing_checkout(core, data):
                    continue
                with self.subTest(tile=tile):
                    root = Path(directory) / data['name']
                    root.mkdir()
                    paths = [transport_for(core, channel) for channel in ('instruction', 'data')]
                    supplied = [manifests.load_inherited(path, manifests.COMPONENT, ())[0] for path in paths]
                    fetch, access = (component['entrypoints'][channel + '_cache']['top']
                                     for component, channel in zip(supplied, ('instruction', 'data')))
                    (root / 'plain.sv').write_text(f'''
`include "icache_if.vh"
`include "dcache_if.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
module plain_instruction(input logic clk, input logic n_rst, icache_if.cache fetch, cache_fabric_if.icache bus);
    {fetch} transport(clk, n_rst, fetch, bus);
endmodule
module plain_data(input logic clk, input logic n_rst, dcache_if.cache data, cache_fabric_if.dcache bus,
                  coherent_bus_if.cache coherent);
    {access} transport(clk, n_rst, data, bus, coherent);
endmodule
''')
                    interfaces = {**supplied[0]['interfaces'], **supplied[1]['interfaces']}
                    component = root / 'component.toml'
                    verification = (paths[1].parent / supplied[1]['verification']).resolve()
                    component.write_text('name = "plain"\nfiles = ["plain.sv"]\n'
                        f'verification = {json.dumps(str(verification))}\n'
                        f'dependencies = {json.dumps(sorted(set(map(str, paths))))}\n[interfaces]\n'
                        + ''.join(f'{key} = {json.dumps(value)}\n' for key, value in interfaces.items())
                        + '[capabilities]\nallocates_lines = false\n'
                        + ''.join(f'[entrypoints.{channel}_cache]\ntop = "plain_{channel}"\nfiles = ["plain.sv"]\n'
                                  for channel in ('instruction', 'data')))
                    config = tile_soc(root, core, instruction_cache=component, data_cache=component)
                    layout = Layout(config, build_root=root / 'build')
                    result = subprocess.run(['verilator', '--lint-only', '--timing', '-Wno-fatal', '-DSYNTHESIS',
                        *layout.verilator_flags(), '--top-module', layout.synthesis_top('tile'),
                        *map(str, layout.synthesis_sources('tile'))], capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)

    def test_core_swap_edits_only_the_tile(self):
        cores = []
        for tile in TILES:
            core = tile.parent / manifests.load(tile, manifests.TILE)['core']
            data, _ = manifests.load_inherited(core, manifests.COMPONENT, ())
            if {'instruction', 'data'} <= data['interfaces'].keys() and not missing_checkout(core, data):
                cores.append(core)
        if len(cores) < 2:
            self.skipTest('Two available core manifests with cache ports are required')
        with tempfile.TemporaryDirectory() as directory:
            config = tile_soc(directory, cores[0])
            first = Layout(config, build_root=config.parent / 'first')
            tile = config.parent / 'tile.toml'
            original = tile.read_text()
            before, after = map(lambda path: json.dumps(str(path)), cores[:2])
            self.assertEqual(original.count(before), 1)
            tile.write_text(original.replace(before, after))
            second = Layout(config, build_root=config.parent / 'second')
            self.assertEqual(first.cache_components, second.cache_components)
            self.assertEqual(second.core_path, cores[1])
            for selected in (first, second):
                capabilities = selected.core['capabilities']
                self.assertEqual(selected.software_target['compiler']['march'],
                                 selected.core.get('isa', capabilities['native_march']))

    def test_cache_port_has_no_implicit_transport(self):
        tile = TILES[0]
        core = tile.parent / manifests.load(tile, manifests.TILE)['core']
        with tempfile.TemporaryDirectory() as directory:
            config = tile_soc(directory, core, instruction_cache=False)
            with self.assertRaisesRegex(ValueError, 'instruction_cache must name a component'):
                Layout(config, build_root=config.parent / 'build')

    def test_replacement_transport_keeps_cache_enable_macros_clear(self):
        tile = TILES[0]
        core = tile.parent / manifests.load(tile, manifests.TILE)['core']
        transport = cache_with('data_cache', allocates=False)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            component = root / 'transport.toml'
            component.write_text(f'extends = {json.dumps(str(transport))}\nname = "fixture_transport"\n')
            config = tile_soc(root, core, instruction_cache=component, data_cache=component)
            layout = Layout(config, build_root=root / 'build')
            header = (layout.generated / 'tile_selection.vh').read_text()
            self.assertEqual({path for path, _, _ in layout.cache_components.values()}, {component})
            self.assertNotIn('`define PRISM_HAS_ICACHE', header)
            self.assertNotIn('`define PRISM_HAS_DCACHE', header)
            self.assertTrue(layout.core['cacheless'])

    def test_bad_cache_contract_is_rejected_before_rtl_elaboration(self):
        tile = TILES[0]
        core = tile.parent / manifests.load(tile, manifests.TILE)['core']
        with tempfile.TemporaryDirectory() as directory:
            config = tile_soc(directory, core, instruction_cache=cache_with('data_cache', allocates=True))
            with self.assertRaisesRegex(ValueError, 'incompatible instruction interface'):
                Layout(config, build_root=config.parent / 'build')


@unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
class TileBlockTests(unittest.TestCase):
    """Verify that [[tiles]] blocks select the hardware that tile manifests select, with their own settings."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-tile-blocks-')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.core = fixture_tile('coherent_pair', 'core')
        self.caches = {key: fixture_tile('coherent_pair', key) for key in ('instruction_cache', 'data_cache')}

    def soc(self, blocks, *, role='coherent_pair', name='soc'):
        """Write the role's SoC with its tiles replaced by TOML text."""
        text, count = re.subn(r'(?m)^(tile|num_tiles) = .*\n', '', soc_text(fixture_path(role)))
        self.assertEqual(count, 2)
        path = self.root / f'{name}.toml'
        path.write_text(text + blocks)
        return path

    def block(self, *lines, **parts):
        parts = {'core': json.dumps(str(self.core)),
                 **{key: json.dumps(str(path)) for key, path in self.caches.items()}, **parts}
        return '\n[[tiles]]\n' + ''.join(f'{key} = {value}\n' for key, value in parts.items()) + ''.join(
            line + '\n' for line in lines)

    def cache_setting(self):
        """Return the data cache's path and one integer setting with another allowed value."""
        path = self.caches['data_cache']
        record, _ = manifests.load_inherited(path, manifests.COMPONENT, ())
        for name, option in record['microarchitecture_options'].items():
            value = record['microarchitecture'].get(name)
            if type(value) is int and option.get('range', [0, 0])[1] > value and name.endswith('IDX_W'):
                return path, name, value + 1
        self.skipTest('The data cache has no larger index width')

    def test_a_block_selects_the_same_hardware_as_tile_and_num_tiles(self):
        tile = self.root / 'tile.toml'
        tile.write_text('name = "listed"\n' + ''.join(
            f'{key} = {json.dumps(str(path))}\n' for key, path in {'core': self.core, **self.caches}.items()))
        text = re.sub(r'(?m)^tile = .*$', lambda _: f'tile = {json.dumps(str(tile))}', soc_text(fixture_path('coherent_pair')))
        path = self.root / 'listed.toml'
        path.write_text(text)
        listed = Layout(path, build_root=self.root / 'build')
        before = {file.name: file.read_text() for file in listed.generated.iterdir() if file.suffix in ('.sv', '.vh', '.svh')}
        shutil.rmtree(self.root / 'build')
        block = Layout(self.soc(self.block('count = 2')), build_root=self.root / 'build')
        after = {file.name: file.read_text() for file in block.generated.iterdir() if file.suffix in ('.sv', '.vh', '.svh')}
        self.assertEqual(before, after)
        self.assertEqual(block.config['num_tiles'], 2)
        # A block that restates the core's ISA and settings uses the core's own manifest.
        record, _ = manifests.load_inherited(self.core, manifests.COMPONENT, ())
        name, value = next(iter(record['microarchitecture'].items()))
        restated = Layout(self.soc(self.block(f'isa = {json.dumps(record["isa"])}',
                                              f'core_settings = {{ {name} = {json.dumps(value)} }}'),
                                   role='scalar'), build_root=self.root / 'restated')
        self.assertEqual(restated.core_path, self.core)

    def test_equal_settings_share_one_manifest_in_any_order(self):
        cache, name, value = self.cache_setting()
        record, _ = manifests.load_inherited(cache, manifests.COMPONENT, ())
        default, option = next((key, option['default']) for key, option in record['microarchitecture_options'].items()
                               if 'default' in option and key not in record['microarchitecture'])
        paths = []
        for settings in ({name: value}, {name: value, default: option}, {default: option, name: value}):
            text = ', '.join(f'{key} = {json.dumps(item)}' for key, item in settings.items())
            choice = f'{{ component = {json.dumps(str(cache))}, settings = {{ {text} }} }}'
            config = {'tiles': tomllib.loads(self.block(data_cache=choice))['tiles']}
            paths.append(tiles.expand(config, 'soc.toml')['tile'])
        self.assertEqual(len(set(paths)), 1)

    def test_blocks_configure_two_copies_of_one_core(self):
        record, _ = manifests.load_inherited(self.core, manifests.COMPONENT, ())
        base, dot, suffix = record['isa'].partition('_')
        self.assertIn('m', base)
        smaller = base[:4] + base[4:].replace('m', '') + dot + suffix
        cache, name, value = self.cache_setting()
        choice = f'{{ component = {json.dumps(str(cache))}, settings = {{ {name} = {value} }} }}'
        path = self.soc(self.block() + self.block(f'isa = {json.dumps(smaller)}', data_cache=choice))
        layout = Layout(path, build_root=self.root / 'build')
        first, second = layout.tiles
        self.assertIn('m', first.isa)
        self.assertNotIn('m', second.isa)
        self.assertNotIn('m', layout.isa)
        self.assertEqual(first.core_path, self.core)
        self.assertEqual(second.core['name'], first.core['name'])
        settings = [tile.cache_components['data'][2]['microarchitecture'][name] for tile in layout.tiles]
        self.assertEqual(settings, [value - 1, value])
        self.assertIn(cache, second.manifests)
        # The part manifests keep their own values.
        self.assertEqual(manifests.load_inherited(self.core, manifests.COMPONENT, ())[0], record)
        result = subprocess.run(['verilator', '--lint-only', '--timing', *MODEL_WARNINGS, *layout.verilator_flags(),
                                 '--top-module', layout.synthesis_top('soc'),
                                 *map(str, layout.synthesis_sources('soc'))], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_errors_cite_the_block(self):
        cache, name, _ = self.cache_setting()
        component = f'component = {json.dumps(str(cache))}'
        for label, blocks, message in (
            ('count', self.block('count = 0'), r'tiles\[0\]\.count must be a positive integer'),
            ('part', self.block() + self.block(core='"absent.toml"'), r'tiles\[1\]\.core names a missing manifest'),
            ('kind', self.block(data_cache='4'), r'tiles\[0\]\.data_cache must name a component'),
            ('component', self.block(data_cache='{ settings = {} }'), r'tiles\[0\]\.data_cache must name a component'),
            ('missing', '\n[[tiles]]\ncount = 1\n', r'tiles\[0\]: missing keys: core, data_cache, instruction_cache'),
            ('unknown', self.block('cores = 2'), r"unknown key 'tiles\[0\]\.cores'"),
            ('shared', self.block(data_cache='{ shared = "data" }'), r"unknown key 'tiles\[0\]\.data_cache\.shared'"),
            ('setting', self.block(data_cache=f'{{ {component}, settings = {{ ABSENT = 1 }} }}'),
             r'tiles\[0\]\.data_cache: unknown microarchitecture\.ABSENT; allowed keys: '),
            ('value', self.block(data_cache=f'{{ {component}, settings = {{ {name} = "x" }} }}'),
             rf'tiles\[0\]\.data_cache: microarchitecture\.{name} must be an integer'),
            ('isa', self.block('isa = "rv64i"'), r'tiles\[0\]\.core: .*isa'),
            ('core setting', self.block('core_settings = { ABSENT = 1 }'), r'tiles\[0\]\.core: .*ABSENT'),
            ('setting name', self.block('core_settings = { "A = 1\\n[capabilities]\\nB" = 1 }'),
             r"tiles\[0\]\.core: 'A = 1.*' is not a setting name"),
            ('setting type', self.block('core_settings = { ABSENT = nan }'),
             r'tiles\[0\]\.core: ABSENT must be a boolean, an integer, a string'),
            ('not a core', self.block(core=json.dumps(str(cache))), r'tiles\[0\]\.core: .* is not a core'),
        ):
            with self.subTest(label=label):
                path = self.soc(blocks, name=label.replace(' ', '_'))
                with self.assertRaisesRegex(ValueError, re.escape(str(path)) + '.*' + message):
                    Layout(path, build_root=self.root / 'invalid')
        text = self.soc(self.block()).read_text()
        path = self.root / 'both.toml'
        path.write_text('num_tiles = 2\n' + text)
        with self.assertRaisesRegex(ValueError, 'tiles replaces tile and num_tiles'):
            Layout(path, build_root=self.root / 'invalid')
        path.write_text('tiles = ["tile.toml", { count = 1 }]\n')
        with self.assertRaisesRegex(ValueError, r'tiles\[0\] must be a table'):
            manifests.load(path, manifests.SOC)
