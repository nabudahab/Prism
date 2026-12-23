"""Verify native synthesis excludes tile integration and preserves private ports.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_core_scope"""
from pathlib import Path
from tests.soc_inputs import soc_config
from tests.source_gate import require_core
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

from scripts.build.layout import Layout
from tests.component_inputs import ComponentFixture

NAMES = ('scalar', 'cacheless', 'upstream', 'serial_core')


class CoreScopeTests(unittest.TestCase):
    """Keep native-core synthesis boundaries independent of tile/cache integration."""

    def test_native_sources_are_component_owned_and_exclude_tile_integration(self):
        for name in NAMES:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as directory:
                require_core(name)
                selected = Layout(soc_config(name), build_root=directory)
                sources = selected.synthesis_sources('core')
                entries = selected.core['entrypoints']
                adapter = {(selected.core_root / path).resolve() for path in entries['core_synthesis']['files']}
                native = {(selected.core_root / path).resolve() for path in entries['core']['files']}
                adapter_only = adapter - native
                tile_only = {(selected.core_root / path).resolve() for path in entries['tile']['files']} - adapter - native
                self.assertTrue(adapter <= set(sources))
                self.assertFalse(tile_only.intersection(sources))
                self.assertFalse(adapter_only.intersection(selected.synthesis_sources('core', wrapper=False)))
                wrappers = selected.components.load(selected.wrapper_path)['entrypoints']
                for scope in ('tile', 'cpu', 'soc'):
                    self.assertEqual(selected.synthesis_top(scope), wrappers[scope]['top'])
                    self.assertFalse(adapter_only.intersection(selected.synthesis_sources(scope)))

    def test_synthesis_top_is_metadata_owned_with_actionable_missing_adapter_error(self):
        with tempfile.TemporaryDirectory() as directory:
            selected = Layout(soc_config('cacheless'), build_root=directory)
            selected.core['entrypoints']['core_synthesis']['top'] = 'renamed_adapter'
            self.assertEqual(selected.synthesis_top('core'), 'renamed_adapter')
            del selected.core['entrypoints']['core_synthesis']
            declared = {(selected.core_root / path).resolve()
                        for path in selected.core['entrypoints']['core']['files']}
            self.assertTrue(declared <= set(selected.synthesis_sources('core', wrapper=False)))
            with self.assertRaisesRegex(ValueError, 'entrypoints.core_synthesis.*BOUNDARY=tile'):
                selected.synthesis_sources('core')

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_elaborated_native_hierarchies_have_live_ports_and_no_cache_or_adapter(self):
        for name in NAMES:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                require_core(name)
                selected = Layout(soc_config(name), build_root=root / 'layout')
                xml = root / 'core.xml'
                result = subprocess.run(['verilator', '--xml-only', '--xml-output', str(xml),
                    '--timing', '-Wno-fatal', '-DSYNTHESIS', *selected.verilator_flags(),
                    '--top-module', selected.synthesis_top('core'),
                    *map(str, selected.synthesis_sources('core'))], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                netlist = ET.parse(xml)
                modules = netlist.findall('./netlist/module')
                names = {m.get('origName') for m in modules}
                self.assertIn(selected.core['entrypoints']['core']['top'], names)
                integrated = {selected.assembly['entrypoints']['soc']['top']}
                for path, entry, data in selected.cache_components.values():
                    integrated.add(data['entrypoints'][entry]['top'])
                self.assertFalse(names.intersection(integrated))
                top = next(m for m in modules if m.get('topModule') == '1')
                ports = {v.get('name'): v.get('dir') for v in top.findall('var') if v.get('dir')}
                self.assertEqual(ports['clk'], 'input')
                self.assertEqual(ports['n_rst'], 'input')
                self.assertTrue(any(v == 'output' for v in ports.values()))
                # The flat synthesis boundary exposes inputs beyond clock and reset.
                self.assertTrue(any(direction == 'input' for name, direction in ports.items()
                                    if name not in ('clk', 'n_rst')))

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_component_width_reaches_component_native_ports(self):
        for lanes, ports in ((1, 1), (8, 2)):
            with self.subTest(lanes=lanes), tempfile.TemporaryDirectory() as directory:
                fixture = ComponentFixture(Path(directory) / 'fixture', lanes, ports)
                selected = fixture.layout( build_root=Path(directory) / 'layout')
                xml = Path(directory) / 'core.xml'
                result = subprocess.run(['verilator', '--xml-only', '--xml-output', str(xml),
                    '-Wno-fatal', '-DSYNTHESIS',
                    *selected.verilator_flags(), '--top-module', selected.synthesis_top('core'),
                    *map(str, selected.synthesis_sources('core'))], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                netlist = ET.parse(xml)
                types = {t.get('id'): t for t in netlist.findall('./netlist/typetable/basicdtype')}
                top = next(m for m in netlist.findall('./netlist/module') if m.get('topModule') == '1')
                for port in ('request_valid', 'response_ready'):
                    dtype = types[top.find(f"var[@name='{port}']").get('dtype_id')]
                    self.assertEqual(abs(int(dtype.get('left')) - int(dtype.get('right'))) + 1, lanes)


if __name__ == '__main__':
    unittest.main()
