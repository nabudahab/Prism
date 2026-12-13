"""Check that tile and component manifests drive compilation and bench inputs."""
from copy import deepcopy
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

from scripts.build import component_tests, layout, manifests
from scripts.build.tiles import load as load_tile
from scripts.gate_level import scope_plan
from tests.soc_inputs import fixture_path, soc_text
from tests.tile_inputs import tile_soc, transport_for

ROOT = Path(__file__).resolve().parents[1]
SCALAR_SOC = fixture_path('scalar')


class CacheSelectionTests(unittest.TestCase):
    """Trace the selected cache manifest through tile bindings, sources and unit benches."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-cache-selection-')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.config = self.root / 'soc.toml'
        self.config.write_text(soc_text(SCALAR_SOC))
        config = manifests.load(self.config, manifests.SOC)
        tile_path = Path(config['tile'])
        tile, self.core_path = load_tile(tile_path)
        if not tile['data_cache']:
            self.skipTest('Fixture tile needs a data cache')
        self.cache_path = (tile_path.parent / tile['data_cache']).resolve()
        self.cache = layout.Components().load(self.cache_path)
        entry = self.cache['entrypoints']['data_cache']
        self.top = entry['top']
        self.sources = {(self.cache_path.parent / source).resolve() for source in entry['files']}
        self.includes = {(self.cache_path.parent / include).resolve() for include in self.cache['include_dirs']}
        self.selected = layout.Layout(self.config, build_root=self.root / 'selected')

    def entry_bench(self):
        bench = self.top + '_tb'
        if bench not in self.cache.get('unit_tests', []):
            self.skipTest('Fixture cache declares no entry-point unit bench')
        return bench

    def test_data_cache_manifest_drives_source_bench_and_check_inventory(self):
        selected = self.selected
        self.assertEqual(selected.cache_components['data'][0], self.cache_path)
        self.assertTrue(self.sources <= set(selected.files))
        for scope in ('tile', 'cpu', 'soc'):
            self.assertTrue(self.sources <= set(selected.synthesis_sources(scope)), scope)
        self.assertTrue(self.sources <= set(scope_plan(selected, 'core')['support']))
        checks = manifests.load(self.cache_path.parent / self.cache['verification'], manifests.CHECKS)
        if 'data_request_bits' in checks:
            self.assertEqual(selected.tile_checks['data_request_bits'], checks['data_request_bits'])
        self.assertTrue(self.includes <= set(selected.include_dirs))
        for bench in self.cache.get('unit_tests', []):
            self.assertTrue(selected.bench(bench + '.sv').is_file())
        header = (selected.generated / 'tile_selection.vh').read_text()
        self.assertIn(f'`define PRISM_DCACHE_MODULE {self.top}\n', header)
        self.assertNotIn('tiles', selected.software_target)

    def test_coherent_port_requires_a_core_that_connects_it(self):
        if 'coherent' not in self.cache.get('interfaces', {}):
            self.skipTest('Fixture cache needs a coherent port')
        original = layout.Components.load

        def load(components, path, active=()):
            data = original(components, path, active)
            if Path(path).resolve() == self.core_path:
                data = deepcopy(data)
                del data['interfaces']['coherent']
            return data

        with patch.object(layout.Components, 'load', load):
            with self.assertRaisesRegex(ValueError, 'coherent port .* cannot connect'):
                layout.Layout(self.config, build_root=self.root / 'no-coherent')

    def test_coherent_and_array_defines_are_reserved(self):
        original = layout.Components.load
        for define in ('PRISM_TILE_ARRAY', 'PRISM_TILE_CLUSTER_MODULE', 'PRISM_FABRIC_COHERENT'):
            def load(components, path, active=()):
                data = original(components, path, active)
                if Path(path).resolve() == self.core_path:
                    data = deepcopy(data)
                    data['integration']['defines'] = [define]
                return data

            with self.subTest(define=define), patch.object(layout.Components, 'load', load):
                with self.assertRaisesRegex(ValueError, 'reserved integration define'):
                    layout.Layout(self.config, build_root=self.root / define)

    def cache_with_defines(self, cache_defines, core_defines=None):
        """Load Components with the fixture data-cache entry point (and optionally the core) declaring defines."""
        original = layout.Components.load

        def load(components, path, active=()):
            data = original(components, path, active)
            if Path(path).resolve() == self.cache_path:
                data = deepcopy(data)
                data['entrypoints']['data_cache']['integration'] = {'defines': cache_defines}
            elif Path(path).resolve() == self.core_path and core_defines is not None:
                data = deepcopy(data)
                data.setdefault('integration', {})['defines'] = core_defines
            return data

        return patch.object(layout.Components, 'load', load)

    def test_cache_integration_defines_reach_the_tile_selection_once(self):
        # A probe that the core also declares is emitted once.
        with self.cache_with_defines(['PRISM_TEST_CACHE_PROBE', 'PRISM_TEST_SHARED_PROBE'],
                                     ['PRISM_TEST_SHARED_PROBE']):
            selected = layout.Layout(self.config, build_root=self.root / 'cache-defines')
        header = (selected.generated / 'tile_selection.vh').read_text()
        self.assertEqual(header.count('`define PRISM_TEST_CACHE_PROBE\n'), 1)
        self.assertEqual(header.count('`define PRISM_TEST_SHARED_PROBE\n'), 1)
        for define in ('PRISM_TILE_ARRAY', 'not-an-identifier'):
            with self.subTest(define=define), self.cache_with_defines([define]):
                with self.assertRaisesRegex(ValueError, 'reserved integration define'):
                    layout.Layout(self.config, build_root=self.root / 'reserved-cache-define')

    def test_cache_defines_follow_the_selected_entry_point(self):
        # A dual-role component declares one define per entry point. Selected for one
        # channel beside a transport without defines, it emits only that entry point's.
        transport = transport_for(self.core_path, 'data')
        if not transport or not {'instruction_cache', 'data_cache'} <= layout.Components().load(transport)['entrypoints'].keys():
            self.skipTest('Fixture core needs a transport with both cache entry points')
        dual = self.root / 'dual_role' / 'component.toml'
        dual.parent.mkdir()
        dual.write_text(f'extends = {json.dumps(str(transport))}\n'
                        'name = "dual_role_probe"\n'
                        '[entrypoints.instruction_cache.integration]\ndefines = ["PRISM_TEST_INSTRUCTION_PROBE"]\n'
                        '[entrypoints.data_cache.integration]\ndefines = ["PRISM_TEST_DATA_PROBE"]\n')
        for channel, define in (('instruction', 'PRISM_TEST_INSTRUCTION_PROBE'), ('data', 'PRISM_TEST_DATA_PROBE')):
            caches = {'instruction_cache': transport, 'data_cache': transport, f'{channel}_cache': dual}
            config = tile_soc(self.root / channel, self.core_path, **caches)
            selected = layout.Layout(config, build_root=self.root / channel / 'build')
            header = (selected.generated / 'tile_selection.vh').read_text()
            with self.subTest(channel=channel):
                self.assertIn(f'`define {define}\n', header)
                self.assertEqual(header.count('PRISM_TEST_'), 1)

    def test_unit_runner_includes_each_cache_library_once(self):
        from scripts import run_sv_test

        class CommandCaptured(Exception):
            pass

        bench = self.entry_bench()
        self.selected.component_unit_tests = [bench]
        # Both default benches and manifest cases construct the full Verilator
        # command before compilation. Stop there, before running the simulator.
        with (patch.object(component_tests.artifacts, 'compile_model', side_effect=CommandCaptured) as compile_model,
              patch.object(run_sv_test, 'compile_model', compile_model),
              patch.object(run_sv_test, 'store'),
              self.assertRaises(CommandCaptured)):
            component_tests.run_tile_benches(self.selected, self.root / 'units')
        command = compile_model.call_args.args[0]
        self.assertEqual(command[command.index('--top-module') + 1], bench)
        libraries = [command[index + 1] for index, argument in enumerate(command) if argument == '-y']
        for include in self.includes:
            self.assertEqual(libraries.count(str(include)), 1)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_cache_bench_elaborates_the_manifest_entry_point(self):
        selected = self.selected
        bench = self.entry_bench()
        bench_source = selected.bench(bench + '.sv')
        xml = self.root / 'design.xml'
        sources = [str(path) for path in selected.files if path.suffix in ('.sv', '.v')]
        result = subprocess.run(['verilator', '--xml-only', '--xml-output', str(xml), '--timing',
            '-Wno-fatal', *selected.verilator_flags(), '--top-module', bench, '-I' + str(bench_source.parent),
            *sources, str(bench_source)],
            capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        document = ET.parse(xml)
        files = {node.get('id'): node.get('filename') for node in document.findall('./files/file')}
        modules = [node for node in document.findall('./netlist/module') if node.get('origName') == self.top]
        self.assertTrue(modules, self.top)
        for module in modules:
            self.assertIn(Path(files[module.get('loc').split(',')[0]]).resolve(), self.sources)


if __name__ == '__main__':
    unittest.main()
