"""Check bench discovery and execution order for SoC suites.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_unit_benches
Unit-mode tests record simulator commands instead of running them. The
supplied-SoC test builds each Layout in a temporary directory and resolves
every selected bench without compiling it.
"""
import contextlib
from dataclasses import replace
import io
import json
from pathlib import Path
import tempfile
import tomllib
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts.build import bench_cases, component_tests, manifests, test_inventory, vendor
from scripts.build.bench_bindings import covered_parts, roles
from scripts.build.bench_cases import applicable, integration_benches
from scripts.build.components import Components
from scripts.build.layout import Layout
from scripts.build.tiles import expand
from tests.soc_inputs import ROOT, fixture_input, fixture_path, fixture_tile, soc_text


def supplied_socs():
    """Return the supplied SoC manifests whose vendor sources are present."""
    paths = [path for directory in ('configs', 'verification/configs')
             for path in sorted((ROOT / directory).glob('*.toml'))]
    return [path for path in paths
            if 'socs' not in tomllib.loads(path.read_text()) and not vendor.missing_for_socs([path])]


def declared_parts(path):
    """Read each covers tag's tile and component manifests from the SoC's own manifests.

    This does not use the tag lookup that COVERS and the CI plan share. Each
    supplied SoC names a device after its bench role."""
    soc, _ = manifests.load_inherited(path, manifests.SOC, manifests.SOC_PATHS, ('peripherals',))
    soc = expand(soc, path)
    tiles = [Path(tile) for tile in soc.get('tiles') or [soc['tile']] * soc.get('num_tiles', 1)]
    fabric = Path(soc['fabric'])
    parts = {'tile': (tiles, []), 'fabric': ([], [fabric])}
    if 'coherent' in manifests.load_inherited(fabric, manifests.COMPONENT, ())[0].get('interfaces', {}):
        parts['coherent'] = parts['fabric']
    for slot, component in soc['components'].items():
        parts[slot] = [], [Path(component)]
    for name, device in soc['peripherals'].items():
        component = Path(device['component'])
        record, _ = manifests.load_inherited(component, manifests.COMPONENT, ())
        if 'bus_master' in record:
            parts['fabric_masters'] = parts['fabric']
        if name in {role['name'] for role in record.get('bench_roles', [])}:
            parts[name] = [], [component]
    return parts


class UnitModeTests(unittest.TestCase):
    """Check declared bench selection and the sources and cases each unit run receives."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='prism-unit-mode-')
        self.addCleanup(temporary.cleanup)
        self.verify = Path(temporary.name) / 'verify'
        self.commands = []

    def run_units(self, names):
        self.verify.parent.mkdir(parents=True, exist_ok=True)
        for name in names:
            (self.verify.parent / f'{name}.sv').write_text(f'module {name}; endmodule\n')
        layout = SimpleNamespace(core={'unit_tests': names, 'capabilities': {'private_unit_sources': ['execute.sv']}},
                                 core_root=self.verify.parent, component_unit_tests=names, files=[],
                                 verify_dir=self.verify.parent / 'layout-verify',
                                 verilator_flags=lambda: [], bench_parameters=lambda bench: {},
                                 bench=lambda name: self.verify.parent / name)
        console = io.StringIO()
        with patch.object(component_tests.artifacts, 'execute',
                          side_effect=lambda command, log, **options: self.commands.append(
                              (list(map(str, command)), log))), \
                patch.object(component_tests.artifacts, 'store',
                             return_value=SimpleNamespace(bind=lambda path, **options: path)), \
                contextlib.redirect_stdout(console):
            component_tests.run_tile_benches(layout, self.verify)
        return [line for line in console.getvalue().splitlines() if not line.startswith('Building model ')]

    def test_tile_runner_builds_and_runs_declared_benches_in_order(self):
        lines = self.run_units(['first_tb', 'second_tb'])
        self.assertEqual(lines, ['PASS first_tb: core contract', 'PASS second_tb: core contract'])
        models = [Path(command[command.index('--Mdir') + 1]) for command, _ in self.commands[::2]]
        self.assertEqual([log for _, log in self.commands],
                         [models[0] / 'compile.log', self.verify / 'first_tb/test.log',
                          models[1] / 'compile.log', self.verify / 'second_tb/test.log'])
        build, simulate = self.commands[0][0], self.commands[1][0]
        self.assertEqual(build[build.index('--top-module') + 1], 'first_tb')
        self.assertEqual(build[-4:-2], [str(self.verify.parent / 'execute.sv'), str(self.verify.parent / 'first_tb.sv')])
        self.assertEqual(simulate, [str(models[0] / 'simulate')])

    def test_lint_uses_the_core_declared_sources_for_a_private_unit(self):
        from scripts.build.lint import lint
        root = self.verify.parent
        source = root / 'private_stage.sv'
        support = root / 'support.sv'
        layout = SimpleNamespace(root=root, core_root=root,
                                 core={'capabilities': {'private_unit_sources': [support.name]}},
                                 files=[root / 'assembly.sv'], bench_parameters=lambda bench: {},
                                 verilator_flags=lambda: [])
        commands = []
        lint(layout, source, run=lambda command, **kwargs: commands.append(command))
        self.assertEqual(commands[0][-2:], [str(support), str(source)])

    def test_system_integration_uses_the_case_table(self):
        from scripts.build import bench_cases
        from tests.soc_inputs import soc_config
        selected = Layout(soc_config('scalar'), build_root=self.verify / 'layout')
        descriptions = bench_cases.integration_benches(selected)
        self.assertTrue(descriptions)
        expected = [(description.top, case['name']) for description in descriptions
                    for case in bench_cases.select(description, selected, all_cases=True)]
        with patch.object(bench_cases, 'run_case') as run_case:
            for target in component_tests.integration_targets(selected):
                target.run(self.verify / target.name, None, {})
        self.assertEqual([(call.args[0].top, call.args[1]['name'])
                          for call in run_case.call_args_list], expected)

    def test_adjacent_unit_table_runs_declared_cases_in_order(self):
        from scripts.build.objects import simulation_bench
        from tests.soc_inputs import soc_config
        selected = Layout(soc_config('scalar'), build_root=self.verify / 'layout')
        from scripts.build.bench_cases import available, default_program_bench
        program_bench = default_program_bench(selected, Path('fixture.S'))
        selected.component_unit_tests = [program_bench.top]
        with patch('scripts.build.bench_cases.run_case') as run_case:
            component_tests.run_tile_benches(selected, self.verify)
        records = [call.args[1] for call in run_case.call_args_list]
        self.assertEqual(records, available(simulation_bench(program_bench.source, selected), selected))
        self.assertTrue(all(call.args[2] is selected for call in run_case.call_args_list))


class SocBenchSelectionTests(unittest.TestCase):
    """Check that installed devices and fabrics determine the SoC bench suite."""

    def selection(self, layout, covers=None):
        """Return the tiles, component benches, runner manifests and SoC cases a run selects."""
        with patch.object(component_tests, 'run_runners', return_value=[]) as runners, \
                patch.object(component_tests, 'missing', return_value=[]), \
                patch.object(component_tests, 'run_bench') as benches, \
                patch.object(component_tests, 'run_tile_benches') as tiles, \
                patch('scripts.build.bench_cases.run_case') as cases, \
                patch('scripts.build.test_inventory.report', return_value=[]) as inventory, \
                patch.object(component_tests.artifacts, 'session', return_value=contextlib.nullcontext()):
            component_tests.run_soc(layout, SimpleNamespace(record={}), covers=covers)
        self.assertEqual(inventory.call_count, int(covers is None))
        return ([call.args[:2] for call in tiles.call_args_list],
                [call.args[:3] for call in benches.call_args_list],
                [(call.args[0], call.args[2]) for call in runners.call_args_list],
                [(call.args[0].top, call.args[1]['name'], call.args[3]) for call in cases.call_args_list])

    def test_each_covers_tag_names_its_declared_part_on_every_supplied_soc(self):
        # The supplied SoCs include mixed caches, inherited cores and two roles that share a component.
        installed = set()
        with tempfile.TemporaryDirectory(prefix='prism-covers-') as directory:
            for path in supplied_socs():
                layout = Layout(path, build_root=Path(directory) / path.stem)
                parts = declared_parts(path)
                installed |= parts.keys()
                tags = {tag for bench in integration_benches(layout) for case in bench.cases
                        for tag in case.get('covers', [])} | roles(layout).keys() | layout.soc_components.keys()
                for tag in sorted(tags | parts.keys()):
                    with self.subTest(soc=path.name, tag=tag):
                        tiles, components = covered_parts(layout, tag)
                        self.assertEqual(([tile.tile_path for tile in tiles], components),
                                         parts.get(tag, ([], [])))
        self.assertLessEqual({'tile', 'fabric', 'coherent', 'fabric_masters'}, installed)

    def test_covers_selects_each_declared_part_and_its_tagged_cases_from_the_suite(self):
        for role in ('scalar', 'coherent_pair', 'extended_devices'):
            path = fixture_path(role)
            with tempfile.TemporaryDirectory(prefix='prism-covers-') as directory:
                layout = Layout(path, build_root=Path(directory))
                suite = self.selection(layout)
                for tag, (tiles, components) in sorted(declared_parts(path).items()):
                    with self.subTest(soc=role, tag=tag):
                        selected = self.selection(layout, tag)
                        # A run is the suite's own calls, in order, for the tag's parts.
                        for part, whole in zip(selected, suite, strict=True):
                            self.assertEqual(part, [call for call in whole if call in part])
                        expected = [(bench.top, case['name']) for bench in integration_benches(layout)
                                    for case in bench.cases
                                    if tag in case.get('covers', []) and applicable(case, layout)]
                        self.assertEqual([call[:2] for call in selected[3]], expected)
                        if tag == 'tile':
                            members = {(tile.parent / tomllib.loads(tile.read_text())[key]).resolve()
                                       for tile in tiles for key in ('core', 'instruction_cache', 'data_cache')}
                            self.assertEqual(selected[:3],
                                             (suite[0], [], [call for call in suite[2] if call[0] in members]))
                        else:
                            self.assertEqual(selected[0], [])
                            self.assertEqual({call[0] for call in selected[2]}, set(components))
                            self.assertEqual([call[:2] for call in selected[1]],
                                             [(component, name) for component in components
                                              for name in Components().load(component).get('unit_tests', [])])

    def test_covers_keeps_every_case_of_a_registered_bench_that_pins_one(self):
        with tempfile.TemporaryDirectory(prefix='prism-covers-') as directory:
            layout = Layout(fixture_path('scalar'), build_root=Path(directory))
            tagged = [(bench, [case['name'] for case in bench.cases
                               if 'tile' in case.get('covers', []) and applicable(case, layout)])
                      for bench in integration_benches(layout)]
            bench, names = max(tagged, key=lambda item: len(item[1]))
            self.assertGreater(len(names), 1)
            pinned = replace(bench, case_name=names[0])
            with patch('scripts.build.bench_cases.integration_benches', return_value=[pinned]):
                suite, = component_tests.integration_targets(layout)
                covered, = component_tests.integration_targets(layout, covers='tile')
            self.assertLessEqual(set(names), set(suite.cases))
            self.assertEqual(covered.cases, tuple(names))

    def test_covers_rejects_tags_that_would_check_nothing(self):
        with tempfile.TemporaryDirectory(prefix='prism-covers-') as directory:
            layout = Layout(fixture_path('scalar'), build_root=Path(directory))
            installed = next(iter(layout.soc_components))
            with self.assertRaisesRegex(ValueError, f'COVERS=no_such_part is an unknown tag.*{installed}') as unknown:
                self.selection(layout, 'no_such_part')
            # The scalar fabric has neither a coherent interface nor bus master ports.
            for tag in ('coherent', 'fabric_masters'):
                self.assertNotIn(tag, str(unknown.exception))
                with self.subTest(tag=tag), self.assertRaisesRegex(ValueError, f'COVERS={tag} names a part.*not install'):
                    self.selection(layout, tag)

    def test_covers_rejects_an_installed_part_without_checks(self):
        with tempfile.TemporaryDirectory(prefix='prism-covers-') as directory:
            root = Path(directory)
            (root / 'ram.toml').write_text(f'extends = "{fixture_input("scalar", "components", "ram")}"\n'
                                           'unit_tests = []\n')
            (root / 'soc.toml').write_text(f'extends = "{fixture_path("scalar")}"\n'
                                           '[components]\nram = "ram.toml"\n')
            layout = Layout(root / 'soc.toml', build_root=root / 'layout')
            self.assertEqual(covered_parts(layout, 'ram'), ([], [root / 'ram.toml']))
            self.assertTrue(self.selection(layout, 'ram')[3])
            with patch.object(component_tests, 'integration_targets', return_value=[]), \
                    self.assertRaisesRegex(ValueError, 'COVERS=ram selects no bench, example, runner or applicable case'):
                self.selection(layout, 'ram')
            (root / 'main.c').touch()
            with (root / 'ram.toml').open('a') as manifest:
                manifest.write('examples = ["main.c"]\n')
            with patch.object(component_tests, 'integration_targets', return_value=[]):
                self.assertEqual([call[0] for call in self.selection(layout, 'ram')[2]], [root / 'ram.toml'])

    def test_an_unfinished_example_stops_only_the_runs_that_compile_it(self):
        with tempfile.TemporaryDirectory(prefix='prism-examples-') as directory:
            root = Path(directory)
            (root / 'ram.toml').write_text(f'extends = "{fixture_input("scalar", "components", "ram")}"\n'
                                           'examples = ["absent.c"]\n')
            (root / 'soc.toml').write_text(f'extends = "{fixture_path("scalar")}"\n'
                                           '[components]\nram = "ram.toml"\n')
            record = Components().load(root / 'ram.toml')
            layout = Layout(root / 'soc.toml', build_root=root / 'layout')
            for targets in (component_tests.soc_targets(layout),
                            component_tests.component_targets(root / 'ram.toml', root / 'component')):
                self.assertLessEqual(set(record['unit_tests']), {target.name for target in targets})
            with self.assertRaisesRegex(ValueError, 'examples names a missing file: .*absent.c'):
                component_tests.run_runners(root / 'ram.toml', record, root / 'output', None)

    def test_supplied_socs_run_fabric_benches_once_and_resolve_every_bench(self):
        with tempfile.TemporaryDirectory(prefix='prism-soc-benches-') as directory:
            for path in supplied_socs():
                with self.subTest(soc=path.name):
                    layout = Layout(path, build_root=Path(directory) / path.stem)
                    benches = []

                    def record(manifest, name, output, action, components):
                        component_tests.find_bench(components, manifest, name)
                        benches.append((manifest, name))

                    action = SimpleNamespace(record={})
                    with patch.object(component_tests, 'run_runners', return_value=[]), \
                            patch.object(component_tests, 'missing', return_value=[]), \
                            patch.object(component_tests, 'run_bench', side_effect=record), \
                            patch.object(component_tests, 'run_tile_benches') as units, \
                            patch('scripts.build.bench_cases.run_case') as integration, \
                            patch('scripts.build.test_inventory.report'), \
                            patch.object(component_tests.artifacts, 'session', return_value=contextlib.nullcontext()), \
                            contextlib.redirect_stdout(io.StringIO()):
                        component_tests.run_soc(layout, action)
                    tile = layout.tiles[0] if layout.multitile else layout
                    self.assertEqual([call.args[0] for call in units.call_args_list],
                                     list(component_tests.distinct_tiles(layout)))
                    from scripts.build.bench_cases import integration_benches
                    self.assertEqual({call.args[0].top for call in integration.call_args_list},
                                     {description.top for description in integration_benches(layout)})
                    # A core bench named after its own entry point runs on its own; the others run in the tile.
                    tops = {entry['top'] + '_tb' for name, entry in tile.core['entrypoints'].items()
                            if name not in component_tests.TILE_ENTRIES}
                    unit = [name for name in tile.core.get('unit_tests', []) if name not in tops]
                    alone = [name for name in tile.core.get('unit_tests', []) if name in tops]
                    self.assertFalse({name for _, name in benches} & set(unit))
                    self.assertEqual([item for item in benches if item[1] in alone],
                                     [(tile.core_path, name) for name in alone])
                    self.assertFalse(set(alone) & set(test_inventory.tile_benches(tile)))
                    fabric = Components().load(layout.fabric_path).get('unit_tests', [])
                    self.assertEqual([name for manifest, name in benches if manifest == layout.fabric_path], fabric)
                    for name in unit:
                        tile.bench(f'{name}.sv')


class StandaloneCoreBenchTests(unittest.TestCase):
    """Check that a core bench with its own entry point runs on its own, as in its component suite."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-standalone-core-')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        parent = fixture_tile('scalar', 'core')
        record = Components().load(parent)
        self.tile_tests = record['unit_tests']
        tests = json.dumps([*self.tile_tests, 'fixture_adapter_tb'])
        directories = json.dumps([*(str(parent.parent / item) for item in record['test_dirs']), '.'])
        self.core = self.root / 'core.toml'
        self.core.write_text(f'extends = "{parent}"\nunit_tests = {tests}\ntest_dirs = {directories}\n'
                             '[entrypoints.adapter]\ntop = "fixture_adapter"\nfiles = ["fixture_adapter.sv"]\n')
        (self.root / 'fixture_adapter.sv').write_text('module fixture_adapter; endmodule\n')
        (self.root / 'fixture_adapter_tb.sv').write_text('module fixture_adapter_tb; endmodule\n')
        self.write_tile('tile', 'scalar')
        (self.root / 'soc.toml').write_text(f'extends = "{fixture_path("scalar")}"\ntile = "tile.toml"\n')
        self.layout = Layout(self.root / 'soc.toml', build_root=self.root / 'layout')

    def write_tile(self, name, role):
        caches = ''.join(f'{key} = "{fixture_tile(role, key)}"\n' for key in ('instruction_cache', 'data_cache'))
        (self.root / f'{name}.toml').write_text(f'name = "{name}"\ncore = "core.toml"\n{caches}')

    def run_soc(self, covers=None, layout=None):
        """Return the bench runs outside the tile and the tile benches a SoC run selects."""
        tiles = []
        with patch.object(component_tests, 'run_runners', return_value=[]), \
                patch.object(component_tests, 'missing', return_value=[]), \
                patch.object(component_tests, 'run_bench') as benches, \
                patch.object(component_tests, 'run_tile_benches',
                             side_effect=lambda tile, *args: tiles.extend(test_inventory.tile_benches(tile))), \
                patch('scripts.build.bench_cases.run_case'), \
                patch('scripts.build.test_inventory.report', return_value=[]), \
                patch.object(component_tests.artifacts, 'session', return_value=contextlib.nullcontext()):
            component_tests.run_soc(layout or self.layout, SimpleNamespace(record={}), covers=covers)
        return [(call.args[0], call.args[1]) for call in benches.call_args_list], tiles

    def test_soc_suite_runs_the_bench_once_and_outside_the_tile(self):
        benches, tiles = self.run_soc()
        self.assertEqual([item for item in benches if item[1] == 'fixture_adapter_tb'],
                         [(self.core, 'fixture_adapter_tb')])
        self.assertNotIn('fixture_adapter_tb', tiles)
        self.assertLessEqual(set(self.tile_tests), set(tiles))

    def test_different_tiles_that_share_a_core_run_its_bench_once(self):
        text = soc_text(fixture_path('coherent_pair'))
        for old, new in ((f'tile = {json.dumps(str(fixture_tile("coherent_pair")))}\n',
                          'tiles = ["first.toml", "second.toml"]\n'), ('num_tiles = 2\n', '')):
            self.assertEqual(text.count(old), 1)
            text = text.replace(old, new)
        (self.root / 'array.toml').write_text(text)
        for name in ('first', 'second'):
            self.write_tile(name, 'coherent_pair')
        layout = Layout(self.root / 'array.toml', build_root=self.root / 'array')
        benches, tiles = self.run_soc(layout=layout)
        self.assertEqual(tiles.count(self.tile_tests[0]), 2)
        self.assertNotIn('fixture_adapter_tb', tiles)
        self.assertEqual([item for item in benches if item[1] == 'fixture_adapter_tb'],
                         [(self.core, 'fixture_adapter_tb')])

    def test_covers_tile_includes_the_bench_and_another_part_does_not(self):
        expected = (self.core, 'fixture_adapter_tb')
        benches, tiles = self.run_soc('tile')
        self.assertEqual(benches, [expected])
        self.assertTrue(tiles)
        self.assertNotIn(expected, self.run_soc('fabric')[0])

    def test_covers_tile_leaves_out_a_cache_that_only_another_part_uses(self):
        buffer = self.root / 'buffer.toml'
        buffer.write_text('unit_tests = ["fixture_buffer_tb"]\n'
                          '[entrypoints.data_cache]\ntop = "fixture_cache"\nfiles = ["cache.sv"]\n'
                          '[entrypoints.buffer]\ntop = "fixture_buffer"\nfiles = ["buffer.sv"]\n')
        closure = test_inventory.component_closure

        def with_buffer(layout):
            components, paths = closure(layout)
            components.load(buffer)
            return components, [buffer, *paths]

        with patch.object(test_inventory, 'component_closure', side_effect=with_buffer):
            self.assertIn((buffer, 'fixture_buffer_tb'), self.run_soc()[0])
            self.assertEqual(self.run_soc('tile')[0], [(self.core, 'fixture_adapter_tb')])

    def test_a_bench_of_two_configured_copies_runs_once_for_each(self):
        runs = []

        def target(name, source, context):
            return bench_cases.BenchTarget(name, Path(source), ('directed',), lambda output, *_: runs.append((context, output)), context)

        targets = [target('unit_tb', '/core/unit_tb.sv', 'first'), target('unit_tb', '/core/unit_tb.sv', 'second')]
        with contextlib.redirect_stdout(io.StringIO()):
            bench_cases.find_target(targets, Path('unit_tb'), 'directed').run(self.root, None, {}, 'directed')
        self.assertEqual(runs, [('first', self.root / '0'), ('second', self.root / '1')])
        with self.assertRaisesRegex(ValueError, 'ambiguous'):
            bench_cases.find_target([*targets, target('unit_tb', '/other/unit_tb.sv', 'third')], Path('unit_tb'), None)

    def test_component_suite_rejects_a_bench_with_two_matching_entry_points(self):
        manifest = self.root / 'ambiguous.toml'
        text = 'unit_tests = ["fixture_adapter_tb"]\ntest_dirs = ["."]\n'
        for entry in ('core', 'adapter'):
            text += f'[entrypoints.{entry}]\ntop = "fixture_adapter"\nfiles = ["fixture_adapter.sv"]\n'
        manifest.write_text(text)
        with patch.object(component_tests, '_run_bench') as run, \
                patch.object(component_tests, 'missing', return_value=[]):
            component_tests.run_component(manifest, self.root / 'output', SimpleNamespace(record={}))
            self.assertEqual(run.call_args.kwargs['entrypoint'], 'adapter')
            run.reset_mock()
            manifest.write_text(text + '[entrypoints.other]\ntop = "fixture_adapter"\nfiles = ["fixture_adapter.sv"]\n')
            with self.assertRaisesRegex(ValueError, r"needs one matching entry point; found \['adapter', 'other'\]"):
                component_tests.run_component(manifest, self.root / 'output', SimpleNamespace(record={}))
            run.assert_not_called()

    def test_component_run_keeps_the_bench_out_of_its_tile_even_when_listed_for_it(self):
        for listed in ('', f'test_tile_benches = {json.dumps([self.tile_tests[0], "fixture_adapter_tb"])}\n'):
            manifest = self.root / 'listed.toml'
            manifest.write_text(listed + f'extends = "{self.core}"\ntest_tile = "{self.root / "tile.toml"}"\n')
            names = [target.name for target in component_tests.component_targets(manifest, self.root / 'component')]
            with self.subTest(listed=listed):
                self.assertEqual(names.count('fixture_adapter_tb'), 1)
                self.assertEqual(names[1:], [self.tile_tests[0]] if listed else self.tile_tests)

    def test_bench_selection_runs_the_bench_on_its_own(self):
        targets = list(component_tests.soc_targets(self.layout))
        target = bench_cases.find_target(targets, Path('fixture_adapter_tb'), None)
        self.assertEqual(target.source, self.root / 'fixture_adapter_tb.sv')
        with patch.object(component_tests, '_run_bench') as run, \
                patch.object(component_tests, 'missing', return_value=[]):
            target.run(self.root / 'output', None, {})
        self.assertEqual(run.call_args.args[:2], (self.core, 'fixture_adapter_tb'))
        self.assertEqual(run.call_args.kwargs['entrypoint'], 'adapter')

    def test_standalone_bench_identifies_each_configured_copy(self):
        array = self.root / 'array.toml'
        block = (f'[[tiles]]\ncore = "{self.core}"\n'
                 f'instruction_cache = "{fixture_tile("coherent_pair", "instruction_cache")}"\n'
                 f'data_cache = "{fixture_tile("coherent_pair", "data_cache")}"\n')
        array.write_text(f'extends = "{fixture_path("coherent_pair")}"\n'
                         f'{block}isa = "rv32i_zicsr_zifencei"\n{block}')
        with patch('scripts.build.tiles.ROOT', self.root):
            layout = Layout(array, build_root=self.root / 'array')
        copies = [tile.core_path for tile in layout.tiles]
        self.assertEqual(len(set(copies)), 2)
        for context in ('', str(array)):
            with self.subTest(context=context):
                targets = component_tests.soc_targets(layout, context=context)
                target = bench_cases.find_target(targets, Path('fixture_adapter_tb'), None)
                with patch.object(component_tests, 'missing', return_value=[]), \
                        patch.object(component_tests, '_run_bench') as run, \
                        contextlib.redirect_stdout(io.StringIO()) as output:
                    target.run(self.root / 'output', None, {'SIMULATOR': 'verilator'})
                selected = [call.args[0] for call in run.call_args_list]
                self.assertCountEqual(selected, copies)
                for manifest, line in zip(selected, output.getvalue().splitlines(), strict=True):
                    self.assertIn(str(manifest), line)
                    if context:
                        self.assertIn(context, line)

    def test_inventory_counts_the_bench_without_listing_it_in_the_tile(self):
        self.assertNotIn('fixture_adapter_tb', test_inventory.tile_benches(self.layout))
        self.assertIn(self.root / 'fixture_adapter_tb.sv', test_inventory.reachable_benches(self.layout))

    def test_component_suite_needs_test_tile_only_for_tile_benches(self):
        parent = 'name = "standalone_core"\n[entrypoints.tile]\ntop = "fixture_tile"\nfiles = ["fixture_adapter.sv"]\n' \
                 '[entrypoints.adapter]\ntop = "fixture_adapter"\nfiles = ["fixture_adapter.sv"]\n'
        manifest = self.root / 'standalone.toml'
        for tests, runs in (('["fixture_adapter_tb"]', 1), ('["fixture_adapter_tb", "fixture_tile_tb"]', 0)):
            manifest.write_text(f'unit_tests = {tests}\ntest_dirs = ["."]\n' + parent)
            with self.subTest(tests=tests), patch.object(component_tests, '_run_bench') as run, \
                    patch.object(component_tests, 'missing', return_value=[]):
                action = SimpleNamespace(record={})
                if runs:
                    component_tests.run_component(manifest, self.root / 'output', action)
                    self.assertEqual(run.call_args.kwargs['entrypoint'], 'adapter')
                else:
                    with self.assertRaisesRegex(ValueError, 'unit benches need test_tile'):
                        component_tests.run_component(manifest, self.root / 'output', action)
                self.assertEqual(run.call_count, runs)


if __name__ == '__main__':
    unittest.main()
