"""Check tile component selection and cache interface compatibility."""

import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

from scripts.build import manifests
from scripts.build.artifacts import MODEL_WARNINGS
from scripts.build.layout import Layout
from scripts.build.vendor import missing_checkout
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
