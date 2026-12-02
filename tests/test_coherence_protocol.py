"""Check cache-owned protocol values, inherited paths and generated compilation inputs."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

from scripts.build import dcache, manifests
from scripts.build.components import Components
from scripts.build.isolation import TOKEN
from scripts.build.layout import Layout
from scripts.build.tiles import load as load_tile
from tests.soc_inputs import fixture_path, soc_text

ROOT = Path(__file__).resolve().parents[1]
SCALAR_SOC = fixture_path('scalar')
ARRAY_SOC = fixture_path('populated_pair')
TILE = Path(manifests.load_inherited(ARRAY_SOC, manifests.SOC, manifests.SOC_PATHS)[0]['tile'])
TILE_RECORD, CORE = load_tile(TILE)
CACHE = (TILE.parent / TILE_RECORD['data_cache']).resolve()
CACHE_RECORD = Components().load(CACHE)
OPTION = CACHE_RECORD['microarchitecture_options']['COHERENCE_PROTOCOL']
DEFAULT = CACHE_RECORD.get('microarchitecture', {}).get('COHERENCE_PROTOCOL', OPTION.get('default'))
ALTERNATE = next(value for value in OPTION['values'] if value != DEFAULT)
ENTRY = CACHE_RECORD['entrypoints']['data_cache']
PACKAGE, = (Path(file).stem for file in CACHE_RECORD['files'] if file.endswith('_uarch_pkg.vh'))


class CoherenceProtocolTests(unittest.TestCase):
    """Check that each coherent cache setting reaches builds and matches the fabric contract."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='prism-coherence-protocol-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def cache(self, value=ALTERNATE, parent=CACHE):
        path = self.root / 'local/protocol_cache.toml'
        path.parent.mkdir(exist_ok=True)
        path.write_text(f'extends = {json.dumps(os.path.relpath(parent, path.parent))}\n'
                        f'[microarchitecture]\nCOHERENCE_PROTOCOL = {json.dumps(value)}\n')
        return path

    def tile(self, cache=None):
        cache = cache or self.cache()
        path = cache.parent / 'protocol_tile.toml'
        instruction = (TILE.parent / TILE_RECORD['instruction_cache']).resolve()
        path.write_text('name = "protocol_tile"\n'
                        f'core = {json.dumps(os.path.relpath(CORE, path.parent))}\n'
                        f'instruction_cache = {json.dumps(os.path.relpath(instruction, path.parent))}\n'
                        f'data_cache = {json.dumps(os.path.relpath(cache, path.parent))}\n')
        return path

    def soc(self, tiles=None, *, tile=None, fabric=None):
        path = self.root / 'soc.toml'
        parent = ARRAY_SOC if tiles else SCALAR_SOC
        text = f'extends = {json.dumps(str(parent))}\nname = "protocol_test"\n'
        if tiles:
            text = soc_text(parent)
            bindings = r'^tile = .*\n|^num_tiles = .*\n'
            expected_bindings = 2
            if fabric is not None:
                bindings += r'|^fabric = .*\n'
                expected_bindings += 1
            text, count = re.subn(bindings, '', text, flags=re.M)
            self.assertEqual(count, expected_bindings)
            text = 'tiles = ' + json.dumps([str(tile) for tile in tiles]) + '\n' + text
        else:
            text += f'tile = {json.dumps(os.path.relpath(tile or self.tile(), path.parent))}\n'
        if fabric is not None:
            text = f'fabric = {json.dumps(str(fabric))}\n' + text
        path.write_text(text)
        return path

    def test_protocol_values_are_bare_identifiers_from_component_options(self):
        for value in OPTION['values']:
            with self.subTest(value=value):
                record = Components().load(self.cache(value))
                self.assertEqual(dcache.protocol(record), value)
                self.assertIn(f'`define PRISM_DCACHE_COHERENCE_PROTOCOL {value}\n',
                              dcache.configuration(record, CACHE))
        invalid = next(value for value in ('FIXTURE_UNKNOWN', 'FIXTURE_UNSUPPORTED') if value not in OPTION['values'])
        for value in ('', invalid, 0, True, [ALTERNATE]):
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, 'COHERENCE_PROTOCOL must be'):
                Components().load(self.cache(value))

    def test_protocol_default_and_coherent_participant_requirements(self):
        option = {'values': ['FIXTURE_ONLY', 'FIXTURE_SHARED'], 'default': 'FIXTURE_SHARED'}
        cache = {'interfaces': {'coherent': 'fixture_coherent_v1'},
                 'microarchitecture_options': {'COHERENCE_PROTOCOL': option}}
        self.assertEqual(dcache.protocol(cache), 'FIXTURE_SHARED')
        self.assertIn('COHERENCE_PROTOCOL FIXTURE_SHARED\n', dcache.configuration(cache, CACHE))
        self.assertNotIn('COHERENCE_PROTOCOL', dcache.configuration({}, CACHE))
        with self.assertRaisesRegex(ValueError, 'COHERENCE_PROTOCOL requires interfaces.coherent'):
            dcache.configuration({**cache, 'interfaces': {}}, CACHE)
        transport = {**cache, 'capabilities': {'allocates_lines': False}}
        with self.assertRaisesRegex(ValueError, 'COHERENCE_PROTOCOL requires a line-allocating coherent cache'):
            dcache.configuration(transport, CACHE)
        transport.pop('microarchitecture_options')
        self.assertIsNone(dcache.protocol(transport))
        self.assertNotIn('COHERENCE_PROTOCOL', dcache.configuration(transport, CACHE))
        with self.assertRaisesRegex(ValueError, 'requires a COHERENCE_PROTOCOL identifier'):
            dcache.configuration({**cache, 'microarchitecture_options': {}}, CACHE)
        for value in (0, 1, 'false', []):
            with self.subTest(allocates_lines=value), self.assertRaisesRegex(ValueError,
                    'capabilities.allocates_lines must be a boolean'):
                dcache.configuration({'capabilities': {'allocates_lines': value}}, CACHE)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_coherent_fabric_checks_selected_protocol_against_its_capabilities(self):
        parent = Path(manifests.load_inherited(ARRAY_SOC, manifests.SOC, manifests.SOC_PATHS)[0]['fabric'])
        fabric = self.root / 'fabric.toml'
        fabric.write_text(f'extends = {json.dumps(str(parent))}\n[capabilities]\n'
                          f'coherence = [{json.dumps(DEFAULT)}]\n')
        tile = self.tile()
        with self.assertRaisesRegex(ValueError, f'COHERENCE_PROTOCOL {ALTERNATE!r} is not supported'):
            Layout(self.soc([tile, TILE], fabric=fabric), build_root=self.root / 'mismatch')

    def test_cache_extends_and_complete_tile_keep_manifest_relative_paths(self):
        parent = self.root / 'parent/cache.toml'
        parent.parent.mkdir()
        parent.write_text(f'extends = {json.dumps(os.path.relpath(CACHE, parent.parent))}\n')
        cache = self.cache(parent=parent)
        tile = self.tile(cache)
        data, core = load_tile(tile)
        self.assertEqual(core, CORE)
        self.assertEqual((tile.parent / data['data_cache']).resolve(), cache)
        selected = Layout(self.soc(tile=tile), build_root=self.root / 'layout')
        for path in (cache, CACHE, parent):
            self.assertIn(path, selected.manifests)
        components = Components()
        record = components.load(cache)
        self.assertEqual(components.inherited_files, [CACHE, parent, cache])
        for key in ('files', 'include_dirs', 'test_dirs'):
            original = Components().load(CACHE)
            self.assertEqual([Path(p) for p in record[key]],
                             [(CACHE.parent / p).resolve() for p in original[key]])
        self.assertEqual(Path(record['verification']), (CACHE.parent / CACHE_RECORD['verification']).resolve())
        self.assertEqual(Path(record['test_tile']), (CACHE.parent / CACHE_RECORD['test_tile']).resolve())
        self.assertIn(parent, components.inherited_files)

    def test_alternate_protocol_compiles_in_simulation_and_synthesis(self):
        selected = Layout(self.soc(), build_root=self.root / 'layout')
        header = selected.generated / 'dcache_config.vh'
        self.assertIn(f'COHERENCE_PROTOCOL {ALTERNATE}\n', header.read_text())
        if shutil.which('verilator'):
            probe = self.root / 'protocol.sv'
            probe.write_text(f'`include "{PACKAGE}.vh"\nmodule protocol;\n'
                             f'localparam bit PROTOCOL_SELECTED = {PACKAGE}::COHERENCE_PROTOCOL == coherence_pkg::{ALTERNATE};\n'
                             'endmodule\n')
            for defines in ([], ['-DSYNTHESIS']):
                xml = self.root / 'protocol.xml'
                result = subprocess.run(['verilator', '--xml-only', '--xml-output', str(xml),
                    *defines, *selected.verilator_flags(), '--top-module', 'protocol', str(probe)],
                    cwd=ROOT, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                value = ET.parse(xml).find("./netlist/module/var[@name='PROTOCOL_SELECTED']/const")
                self.assertEqual(value.get('name'), "1'h1")

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_mixed_slots_have_private_protocol_packages_and_metadata(self):
        tile = self.tile()
        selected = Layout(self.soc([tile, TILE]), build_root=self.root / 'mixed')
        self.assertEqual([r['coherence_protocol'] for r in selected.tile_records], [ALTERNATE, DEFAULT])
        for child, protocol in zip(selected.tiles, (ALTERNATE, DEFAULT)):
            self.assertIn('COHERENCE_PROTOCOL ' + protocol + '\n',
                          (child.generated / 'dcache_config.vh').read_text())
        probe = self.root / 'package.sv'
        probe.write_text(f'`include "{PACKAGE}.vh"\n')
        for defines in ([], ['-DSYNTHESIS', '-UVERILATOR']):
            packages = []
            for child, protocol in zip(selected.tiles, (ALTERNATE, DEFAULT)):
                result = subprocess.run(['verilator', '-E', '-P', *defines, *child.verilator_flags(), str(probe)],
                                        cwd=ROOT, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                package = re.search(rf'package {PACKAGE};[\s\S]*?endpackage', result.stdout)[0]
                tokens = TOKEN.sub(lambda m: '' if m[0].startswith(('//', '/*')) else m[0], package)
                packages.append(re.sub(r'\s+', '', tokens))
                self.assertEqual(packages[-1].count('coherence_pkg::' + protocol + ';'), 1)
            self.assertEqual(packages[0].replace(f'coherence_pkg::{ALTERNATE};', f'coherence_pkg::{DEFAULT};'), packages[1])
        isolated = (selected.generated / 'tile_1.sv').read_text()
        self.assertIn(f'package prism_slot1_{PACKAGE};', isolated)
        self.assertIn(f'coherence_pkg::{DEFAULT}', isolated)
        self.assertIn(f'prism_slot1_{PACKAGE}::COHERENCE_PROTOCOL', isolated)
        for record in selected.tile_records:
            self.assertEqual(record['cache_capabilities']['coherence_protocol'], record['coherence_protocol'])
            self.assertEqual(record['cache_capabilities']['coherence'], CACHE_RECORD['capabilities']['coherence'])
        self.assertEqual(json.loads((selected.generated / 'tiles.json').read_text()), selected.tile_records)


if __name__ == '__main__':
    unittest.main()
