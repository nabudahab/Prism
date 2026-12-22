"""Check that an invented FPGA architecture can replace the memory primitives.

Each fixture writes architecture and platform manifests under a temporary
directory and reads the primitives from the supplied manifests, so no test
names a primitive, an architecture or a board.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_memory_primitives"""
from contextlib import redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from scripts import workflow
from scripts.build import layout, memory_primitives, objects, platforms
from scripts.build.components import Components
from scripts.build.memory_primitives import PORTABLE
from scripts.build.toolchains import quartus
from verification import memory_architecture
from tests.soc_inputs import fixture_board, fixture_path, parked_soc

ROOT = Path(__file__).resolve().parents[1]
HAS_VERILATOR = bool(shutil.which(os.environ.get('VERILATOR', 'verilator')))
MARK = 'invented_architecture_memory' # identifier that only the invented files contain


@unittest.skipUnless(HAS_VERILATOR, 'Verilator preprocessor unavailable')
class ArchitectureTests(unittest.TestCase):
    """Select files, report missing memories and reach every build path."""

    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.soc = layout.Layout(fixture_path('scalar'), build_root=Path(directory.name))
        cls.portable = cls.soc.memory_primitives()
        cls.used = {path: module for path, module in cls.portable.items() if path in cls.soc.synthesis_sources()}

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def architecture(self, omit=(), portable=()):
        """Write an architecture that copies each portable file and adds MARK to it."""
        entries = []
        for source, module in self.portable.items():
            if module in omit:
                continue
            if module in portable:
                entries.append(f'{module} = {json.dumps(PORTABLE)}')
                continue
            text = source.read_text()
            anchor = '\nendmodule'
            self.assertEqual(text.count(anchor), 1, source)
            (self.root / source.name).write_text(text.replace(anchor, f'\n    logic {MARK};{anchor}'))
            entries.append(f'{module} = {json.dumps(source.name)}')
        path = self.root / 'architecture.toml'
        path.write_text('name = "invented"\n[memory_primitives]\n' + '\n'.join(entries) + '\n')
        return path

    def platform(self, architecture=None):
        """Install a platform named invented: the test board, with ARCHITECTURE as its memories."""
        source = ROOT / 'source/platform' / fixture_board() / 'platform.toml'
        folder = self.root / 'source/platform/invented'
        shutil.copytree(source.parent, folder, dirs_exist_ok=True)
        manifest = folder / 'platform.toml'
        lines = [line for line in source.read_text().splitlines() if not line.startswith('architecture =')]
        if architecture is not None:
            lines.insert(0, f'architecture = {json.dumps(str(architecture))}')
        manifest.write_text('\n'.join(lines).replace('"../', f'"{source.parent.parent}/') + '\n')
        installed = patch.object(platforms, 'ROOT', self.root)
        installed.start()
        self.addCleanup(installed.stop)
        return 'invented'

    def test_fpga_sources_take_the_architecture_file_for_each_memory(self):
        kept = sorted(self.used.values())[0]
        architecture = memory_primitives.load(self.architecture(portable=[kept]))
        sources = self.soc.synthesis_sources(architecture=architecture)
        self.assertEqual(len(sources), len(self.soc.synthesis_sources()))
        for path, module in self.used.items():
            with self.subTest(module=module):
                expected = path if module == kept else self.root / path.name
                self.assertIn(expected, sources)
                self.assertEqual(path in sources, module == kept)
        # Simulation keeps compiling the portable files.
        self.assertTrue(set(self.used) <= set(self.soc.files))

    def test_missing_memory_names_the_module_the_manifest_and_the_remedy(self):
        module = sorted(self.used.values())[0]
        path = self.architecture(omit=[module])
        with self.assertRaises(ValueError) as error:
            self.soc.synthesis_sources(architecture=memory_primitives.load(path, 'Platform invented'))
        for text in ('Platform invented', str(path), module, '[memory_primitives]', f'"{PORTABLE}"'):
            self.assertIn(text, str(error.exception))

    def test_unused_memory_may_be_missing(self):
        source, module = next(iter(self.portable.items()))
        architecture = memory_primitives.load(self.architecture(omit=[module]))
        others = [path for path in self.soc.synthesis_sources() if path != source]
        self.assertNotIn(source, architecture.sources(others, self.portable))

    def test_check_accepts_a_complete_architecture_and_rejects_the_others(self):
        module = sorted(self.used.values())[0]
        soc = parked_soc(fixture_path('coherent_pair'), self.root)
        cases = ((self.architecture, None),
                 (lambda: self.architecture(omit=[module]), module),
                 (lambda: None, 'declares no architecture'))
        for index, (select, message) in enumerate(cases):
            with self.subTest(message=message):
                selected = self.platform(select())
                board = self.root / f'board{index}.toml'
                text = fixture_path('board').read_text()
                anchor = f'platform = "{fixture_board()}"'
                self.assertEqual(text.count(anchor), 1)
                text, count = re.subn(r'(?m)^manifest = ".*"', f'manifest = {json.dumps(soc)}', text)
                self.assertEqual(count, 1)
                board.write_text(text.replace(anchor, f'platform = "{selected}"'))
                arguments = workflow.parse(['check', str(board), f'OUTPUT={self.root / f"check{index}"}'], {})
                with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                    if message is None:
                        workflow.dispatch(*arguments)
                    else:
                        with self.assertRaisesRegex(ValueError, message):
                            workflow.dispatch(*arguments)
                if message is None:
                    built = list((self.root / f'check{index}').resolve().rglob('isolated.sv'))
                    self.assertTrue(any(MARK in path.read_text() for path in built), built)

    def test_standalone_synthesis_lists_the_architecture_files(self):
        architecture = memory_primitives.load(self.architecture())
        quartus.write_sources_tcl(self.soc, 'soc', self.root / 'synth', architecture=architecture)
        listed = (self.root / 'synth/sources.tcl').read_text()
        for path in self.used:
            with self.subTest(source=path.name):
                self.assertIn(str(self.root / path.name), listed)

    def test_source_list_for_synthesis_requires_an_architecture(self):
        command = [sys.executable, str(ROOT / 'scripts/build/layout.py'), '--config', str(fixture_path('scalar')),
                   '--format', 'tcl']
        rejected = subprocess.run(command, capture_output=True, text=True)
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn('declares no architecture', rejected.stderr)
        self.assertNotIn('layout_sources', rejected.stdout)
        accepted = subprocess.run([*command, '--architecture', str(self.architecture())],
                                  capture_output=True, text=True, check=True)
        for path in self.used:
            self.assertIn(str(self.root / path.name), accepted.stdout)

    def test_tile_array_compiles_each_memory_once_under_its_own_name(self):
        array = layout.Layout(fixture_path('coherent_pair'), build_root=self.root / 'array')
        architecture = memory_primitives.load(self.architecture())
        for hierarchy in ('cpu', 'soc'):
            with self.subTest(hierarchy=hierarchy):
                sources = array.synthesis_sources(hierarchy, architecture=architecture)
                self.assertEqual(len(sources), len(set(sources)))
                replaced = {path for path in sources if path.parent == self.root}
                self.assertTrue(replaced)
                self.assertFalse(set(self.portable) & set(sources))
        # The slots' generated text instantiates the memories without redefining them.
        slots = '\n'.join(path.read_text() for path in array.files if path.name.startswith('tile_'))
        for module in set(self.portable.values()):
            self.assertNotRegex(slots, rf'\bmodule\s+\w*{module}\b')

    def test_tile_array_replaces_a_memory_that_only_an_entry_point_depends_on(self):
        (self.root / 'entry_store.sv').write_text('module entry_store; endmodule\n')
        (self.root / 'store.toml').write_text(
            'name = "entry_store"\nfiles = ["entry_store.sv"]\n'
            f'[entrypoints.{memory_primitives.ENTRY}]\ntop = "entry_store"\nfiles = ["entry_store.sv"]\n')
        parent = fixture_path('coherent_pair')
        tile = layout.Layout(parent, build_root=self.root / 'pair').tiles[0]
        cache, entry, _ = tile.cache_components['data']
        instructions, _, _ = tile.cache_components['instruction']
        dependencies = [str((cache.parent / name).resolve()) for name in
                        [*tile.components.entry(cache, entry)['dependencies'], self.root / 'store.toml']]
        (self.root / 'cache.toml').write_text(f'extends = {json.dumps(str(cache))}\n'
                                              f'[entrypoints.{entry}]\ndependencies = {json.dumps(dependencies)}\n')
        (self.root / 'tile.toml').write_text(
            f'name = "entry_tile"\ncore = {json.dumps(str(tile.core_path))}\n'
            f'instruction_cache = {json.dumps(str(instructions))}\ndata_cache = "cache.toml"\n')
        (self.root / 'array.toml').write_text(f'extends = {json.dumps(str(parent))}\ntile = "tile.toml"\n')
        array = layout.Layout(self.root / 'array.toml', build_root=self.root / 'array')
        self.assertNotIn('module prism_slot0_entry_store', (array.generated / 'tile_0.sv').read_text())
        self.assertIn(self.root / 'entry_store.sv', array.synthesis_sources())
        with self.assertRaisesRegex(ValueError, 'has no entry_store memory'):
            array.synthesis_sources(architecture=memory_primitives.load(self.architecture()))

    def test_architecture_files_join_the_recorded_inputs(self):
        path = self.architecture()
        inputs = memory_primitives.load(path).inputs()
        self.assertEqual(set(inputs), {path, *(self.root / source.name for source in self.portable)})

    def test_runner_pairs_each_bench_with_the_architecture_file(self):
        kept = sorted(self.portable.values())[0]
        path = self.architecture(portable=[kept])
        manifests = [str(source.parents[1] / 'component.toml') for source in self.portable]
        path.write_text(f'dependencies = {json.dumps(manifests)}\n' + path.read_text())
        runs = {module: (bench, sources) for module, bench, sources in memory_architecture.bench_runs(path)}
        self.assertEqual(set(runs), set(self.portable.values()) - {kept})
        for source, module in self.portable.items():
            if module != kept:
                with self.subTest(module=module):
                    bench, sources = runs[module]
                    self.assertEqual(bench.stem, f'{module}_tb')
                    self.assertIn(self.root / source.name, sources)
                    self.assertNotIn(source, sources)
        path.write_text(path.read_text() + 'absent = "portable"\n')
        with self.assertRaisesRegex(ValueError, 'names absent, which no component in dependencies supplies'):
            list(memory_architecture.bench_runs(path))

    def test_malformed_manifests_are_rejected(self):
        path = self.root / 'architecture.toml'
        for text, message in (('name = "invented"\n', r'needs a \[memory_primitives\] table'),
                              ('[memory_primitives]\nstore = "absent.sv"\n', 'missing source: absent.sv'),
                              ('[memory_primitives]\nstore = ""\n', 'must be a source file'),
                              ('[memory_primitives]\nstore = 3\n', 'must be a source file'),
                              ('extends = "parent.toml"\n[memory_primitives]\n', 'remove extends')):
            with self.subTest(text=text):
                path.write_text(text)
                with self.assertRaisesRegex(ValueError, message):
                    memory_primitives.load(path)
        with self.assertRaisesRegex(ValueError, 'missing manifest'):
            memory_primitives.load(self.root / 'absent.toml', 'Platform invented')

    def test_supplied_architectures_name_supplied_primitives(self):
        for name in sorted(path.parent.name for path in (ROOT / 'source/platform').glob('*/platform.toml')):
            architecture = memory_primitives.for_platform(name)
            if architecture.path is None:
                continue
            with self.subTest(platform=name):
                self.assertEqual(objects.design(architecture.path).kind, 'component')
                components = Components()
                components.load(architecture.path)
                self.assertEqual(set(architecture.files), set(memory_primitives.supplied(components).values()))


if __name__ == '__main__':
    unittest.main()
