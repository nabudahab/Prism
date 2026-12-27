"""Check dependency discovery and advisory coverage against selected hardware.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_test_inventory
"""
import contextlib
import io
import json
from pathlib import Path
import tempfile
import shutil
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from tests.soc_inputs import fixture_input, fixture_path
from scripts.build import test_inventory
from scripts.build.components import Components
from scripts.build.layout import Layout

ROOT = Path(__file__).resolve().parents[1]


class TestInventoryTests(unittest.TestCase):
    """Check that coverage diagnostics follow the elaborated hierarchy and usable benches."""

    @classmethod
    def setUpClass(cls):
        (ROOT / 'local').mkdir(exist_ok=True)

    def test_dependency_bench_runs_in_the_selected_core_context(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'local') as directory:
            layout = Layout(fixture_path('cacheless'), build_root=Path(directory))
            names = test_inventory.tile_benches(layout)
            components, closure = test_inventory.component_closure(layout)
            dependencies = [layout.core_path.parent / value for value in layout.core['dependencies']]
            expected = {}
            for dependency in dependencies:
                dependency = dependency.resolve()
                record = components.load(dependency)
                expected.update((bench, dependency) for bench in record.get('unit_tests', []))
            self.assertTrue(expected)
            for bench, dependency in expected.items():
                self.assertEqual(names.count(bench), 1)
                self.assertLess(closure.index(dependency), closure.index(layout.core_path))
                self.assertEqual(closure.count(dependency), 1)
                self.assertTrue(layout.bench(bench + '.sv').is_file())
            self.assertNotIn(layout.wrapper_path, closure)

    def test_entrypoint_dependency_override_excludes_test_only_fabric(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'local') as directory:
            layout = Layout(fixture_path('scalar'), build_root=Path(directory))
            names = test_inventory.tile_benches(layout)
            other_fabric = fixture_input('coherent_pair', 'fabric')
            fabric_tests = Components().load(other_fabric).get('unit_tests', [])
            self.assertFalse(set(fabric_tests).intersection(names))
            _, paths = test_inventory.component_closure(layout)
            self.assertNotIn(other_fabric, paths)
            self.assertIn(layout.fabric_path, paths)

    def test_xml_uses_instantiated_cells_and_original_names_only(self):
        with tempfile.TemporaryDirectory() as directory:
            xml = Path(directory) / 'design.xml'
            xml.write_text('''<verilator_xml><files>
<file id="a" filename="source/top.sv"/><file id="b" filename="source/leaf.sv"/>
</files><cells><cell submodname="top"><cell submodname="leaf__W2"/></cell></cells>
<netlist><module name="top" origName="top" loc="a,1,1,1,4"/>
<module name="leaf__W2" origName="leaf" loc="b,1,1,1,4"/>
<module name="unused" origName="unused" loc="b,20,1,20,4"/></netlist></verilator_xml>''')
            modules = test_inventory.elaborated_modules(xml)
            self.assertEqual({name for name, _ in modules}, {'top', 'leaf'})
            warnings = test_inventory.module_warnings(modules, {Path('/benches/top_tb.sv')})
            self.assertEqual(len(warnings), 1)
            self.assertIn('WARN no dedicated bench for module leaf (source/leaf.sv)', warnings[0])

    def test_third_party_modules_collapse_into_one_warning_per_core(self):
        vendor = ROOT / 'build/generated/vendor'
        modules = [('first_core', vendor / 'first/first_core.v'),
                   ('first_csr', vendor / 'first/first_csr.v'),
                   ('second_core', vendor / 'second/second_core.v'),
                   ('datapath', ROOT / 'build/upstream/third-unit-0123456789abcdef/datapath.sv'),
                   ('adapter', ROOT / 'source/vendor/adapter.sv')]
        warnings = test_inventory.module_warnings(modules, {Path('/benches/first_csr_tb.sv')})
        self.assertEqual(warnings, [
            f'WARN no dedicated bench for module adapter ({Path("source/vendor/adapter.sv")})',
            'WARN no dedicated benches for pinned third-party modules (first; 1 modules)',
            'WARN no dedicated benches for pinned third-party modules (second; 1 modules)',
            'WARN no dedicated benches for pinned third-party modules (third-unit; 1 modules)'])

    def test_uncovered_installed_features_warn_without_changing_selection(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'local') as directory:
            layout = Layout(fixture_path('scalar'), build_root=Path(directory))
            table = SimpleNamespace(cases=[{'name': 'only_ram', 'covers': ['ram']}])
            with patch('scripts.build.objects.bench', return_value=table):
                warnings = test_inventory.soc_case_warnings(layout)
            self.assertIn('WARN no applicable SoC case declares coverage of uart', warnings)
            self.assertIn(f"WARN no applicable SoC case declares coverage of fabric {layout.fabric['name']}", warnings)
            self.assertTrue(any('tile 0' in warning for warning in warnings))
            self.assertNotIn('WARN no applicable SoC case declares coverage of ram', warnings)

    def test_covered_by_suppresses_warning_only_when_enclosing_bench_is_reachable(self):
        modules = [('leaf', ROOT / 'source/leaf.sv')]
        self.assertEqual(
            test_inventory.module_warnings(modules, {Path('/benches/enclosing_tb.sv')}, {'leaf': {'enclosing_tb'}}),
            [],
        )
        warnings = test_inventory.module_warnings(modules, {Path('/benches/other_tb.sv')}, {'leaf': {'enclosing_tb'}})
        self.assertEqual(warnings, ['WARN no dedicated bench for module leaf (source/leaf.sv)'])

    def test_canonical_modules_resolves_non_zero_slot_origins(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            slot0_src = root / 'slot0_core.sv'
            slot1_src = root / 'slot1_core.sv'
            gen_tile1 = root / 'tile_1.sv'
            slot0_src.write_text('module alpha; endmodule\n')
            slot1_src.write_text('module beta; endmodule\n')
            gen_tile1.write_text('module prism_slot1_beta; endmodule\n')
            layout = SimpleNamespace(
                multitile=True,
                files=[slot0_src, gen_tile1],
                tiles=[SimpleNamespace(files=[slot0_src]), SimpleNamespace(files=[slot1_src])],
            )
            result = test_inventory.canonical_modules(layout, [('prism_slot1_beta', gen_tile1)])
            self.assertEqual(result, [('beta', slot1_src)])

    def test_invalid_covered_by_entries_are_rejected(self):
        for body in ('[covered_by]\nleaf = 123\n', '[covered_by]\n"bad-name" = "ok_tb"\n', '[covered_by]\nleaf = "bad-bench"\n'):
            with self.subTest(body=body), tempfile.TemporaryDirectory() as directory:
                manifest = Path(directory) / 'component.toml'
                manifest.write_text('name = "sample"\n' + body)
                with self.assertRaisesRegex(ValueError, 'covered_by'):
                    Components().load(manifest)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator XML frontend unavailable')
    def test_base_inventory_reports_reachable_benches_and_selected_cases(self):
        for fixture in ('scalar', 'coherent_pair'):
            with self.subTest(fixture=fixture), tempfile.TemporaryDirectory(dir=ROOT / 'local') as directory:
                output = Path(directory)
                layout = Layout(fixture_path(fixture), build_root=output / 'layout')
                warnings = test_inventory.report(layout, output / 'inventory')
                self.assertTrue((output / 'inventory/modules.txt').read_text().strip())
                self.assertEqual(warnings, [])
                self.assertIn('WARN inventory: 0 warning(s)',
                              (output / 'inventory/warnings.txt').read_text())

    def test_system_inventory_includes_generated_wrappers(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            (output / 'manifest.json').write_text('{"socs": []}')
            selected = SimpleNamespace(sources=[], generated=output, layouts={}, uart_bridges={},
                                       verilator_flags=lambda: [])
            def elaborate(command, log, **options):
                (output / 'hierarchy.xml').write_text('''<verilator_xml><files>
<file id="a" filename="generated/prism_system.sv"/></files><cells>
<cell submodname="prism_system"><cell submodname="prism_instance_one"/></cell></cells>
<netlist><module name="prism_system" loc="a,1,1,1,4"/>
<module name="prism_instance_one" loc="a,2,1,2,4"/></netlist></verilator_xml>''')
            with patch.object(test_inventory.artifacts, 'execute', side_effect=elaborate), \
                    contextlib.redirect_stdout(io.StringIO()):
                warnings = test_inventory.report_system(selected, output)
            self.assertEqual(len(warnings), 1)
            self.assertIn('WARN no dedicated bench for module prism_instance_one', warnings[0])

    def test_system_inventory_resolves_shared_names_within_each_soc(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            layouts = {}
            records = []
            elaborated = []
            for owner in ('east', 'west'):
                source = output / f'{owner}.sv'
                source.write_text('module leaf; endmodule\nmodule branch; endmodule\n')
                layouts[owner] = SimpleNamespace(files=[source])
                namespace = {name: f'{owner}_{name}' for name in ('leaf', 'prism_slot1_leaf', 'branch', 'wrapper')}
                records.append({'name': owner, 'namespace': namespace})
                elaborated.extend((name, output / f'{owner}_generated.sv') for name in namespace.values())
            (output / 'manifest.json').write_text(json.dumps({'socs': records}))
            selected = SimpleNamespace(sources=[], generated=output, layouts=layouts, uart_bridges={},
                                       verilator_flags=lambda: [])
            with patch.object(test_inventory.artifacts, 'execute'), \
                    patch.object(test_inventory, 'elaborated_modules', return_value=elaborated), \
                    patch.object(test_inventory, 'reachable_benches', return_value=set()), \
                    patch.object(test_inventory, 'covered_modules', return_value={}), \
                    contextlib.redirect_stdout(io.StringIO()):
                warnings = test_inventory.report_system(selected, output)
            expected = [('branch', 'east.sv'), ('branch', 'west.sv'), ('leaf', 'east.sv'), ('leaf', 'west.sv'),
                        ('wrapper', 'east_generated.sv'), ('wrapper', 'west_generated.sv')]
            shown = output.relative_to(ROOT) if output.is_relative_to(ROOT) else output
            self.assertEqual(warnings, [f'WARN no dedicated bench for module {name} ({shown / file})'
                                        for name, file in expected])

    def test_missing_inventory_is_advisory_and_prints_a_count(self):
        with tempfile.TemporaryDirectory() as directory:
            layout = SimpleNamespace(config_path=Path('/soc.toml'), verilator_flags=lambda: [],
                synthesis_top=lambda scope: 'flat', synthesis_sources=lambda *args, **kwargs: [])
            with patch.object(test_inventory.artifacts, 'execute', side_effect=RuntimeError('elaboration unavailable')), \
                    patch.object(test_inventory, 'soc_case_warnings', return_value=['WARN no applicable SoC case declares coverage of device0']), \
                    contextlib.redirect_stdout(io.StringIO()) as console:
                warnings = test_inventory.report(layout, Path(directory))
            self.assertEqual(len(warnings), 2)
            self.assertIn('WARN inventory: 2 warning(s)', console.getvalue())
            self.assertIn('elaboration unavailable', warnings[0])


if __name__ == '__main__':
    unittest.main()
