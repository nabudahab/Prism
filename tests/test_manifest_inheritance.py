"""Check manifest inheritance, path anchoring, merge, removal, cycles and required keys.

A child's tiles list replaces an inherited tile and num_tiles, and a child's
tile replaces an inherited tiles list. Over one inherited [[tiles]] block, tile
keeps the count and num_tiles replaces only the count.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_manifest_inheritance"""
import json
import os
import shutil
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from tests.soc_inputs import copy_configs, fixture_path, fixture_platform, soc_text
from scripts.build import manifests
from scripts.build.layout import Layout

ROOT = Path(__file__).resolve().parents[1]
BASE = fixture_path('scalar')


def load(path):
    return manifests.load_inherited(path, manifests.SOC, manifests.SOC_PATHS, ('peripherals',))


class InheritanceTests(unittest.TestCase):
    """Verify merge order, path origins and source-specific diagnostics."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-extends-')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def test_child_merges_tables_replaces_values_and_keeps_its_parent(self):
        child = self.write('child.toml', f'extends = {json.dumps(str(BASE))}\nname = "child"\n'
                           'target_clock_mhz = 50\ntest_dirs = ["tb"]\n'
                           '[peripherals.uart]\ninterrupt = "uart"\n'
                           '[peripherals]\ngpio_a = false\n')
        data, files = load(child)
        parent, parents = load(BASE)
        self.assertEqual(files, [*parents, child])
        self.assertEqual(data['target_clock_mhz'], 50)
        self.assertEqual(data['test_dirs'], [str(self.root / 'tb')])
        self.assertNotIn('gpio_a', data['peripherals'])
        # A partial entry merges into the inherited one.
        self.assertEqual(data['peripherals']['uart']['connections'], parent['peripherals']['uart']['connections'])
        self.assertEqual(data['tile'], parent['tile'])
        self.assertEqual(data['boot_service'], parent['boot_service'])

    def test_a_tiles_list_and_a_tile_replace_each_other(self):
        pair = self.write('pair.toml', f'extends = {json.dumps(str(BASE))}\ntile = "p.toml"\nnum_tiles = 2\n')
        listed = self.write('listed.toml', f'extends = {json.dumps(str(pair))}\ntiles = ["a.toml", "b.toml"]\n')
        data, _ = load(listed)
        self.assertEqual(data['tiles'], [str(self.root / 'a.toml'), str(self.root / 'b.toml')])
        self.assertNotIn('tile', data)
        self.assertNotIn('num_tiles', data)
        # A key the child declares itself stays, so the layout reports the conflict.
        counted = self.write('counted.toml', f'extends = {json.dumps(str(pair))}\ntiles = ["a.toml"]\nnum_tiles = 2\n')
        data, _ = load(counted)
        self.assertEqual(data['num_tiles'], 2)
        self.assertNotIn('tile', data)
        repeated = self.write('repeated.toml', 'extends = "listed.toml"\ntile = "c.toml"\n')
        data, _ = load(repeated)
        self.assertEqual(data['tile'], str(self.root / 'c.toml'))
        self.assertNotIn('tiles', data)

    def test_tile_and_num_tiles_apply_to_one_inherited_block(self):
        block = '[[tiles]]\ncore = "core.toml"\ninstruction_cache = false\ndata_cache = { component = "d.toml" }\n'
        self.write('one.toml', block + 'count = 3\n')
        data, _ = load(self.write('count.toml', 'extends = "one.toml"\nnum_tiles = 4\n'))
        self.assertEqual(data, {'tiles': [{'core': str(self.root / 'core.toml'), 'instruction_cache': False,
                                           'data_cache': {'component': str(self.root / 'd.toml')}, 'count': 4}]})
        with self.assertRaisesRegex(ValueError, 'none.toml: num_tiles must be a positive integer'):
            load(self.write('none.toml', 'extends = "one.toml"\nnum_tiles = 0\n'))
        data, _ = load(self.write('tile.toml', 'extends = "one.toml"\ntile = "t.toml"\n'))
        self.assertEqual(data, {'tile': str(self.root / 't.toml'), 'num_tiles': 3})
        data, _ = load(self.write('both.toml', 'extends = "one.toml"\ntile = "t.toml"\nnum_tiles = 1\n'))
        self.assertEqual(data, {'tile': str(self.root / 't.toml'), 'num_tiles': 1})
        # A count does not say which of several blocks it means, so the layout reports the conflict.
        self.write('two.toml', block + block)
        data, _ = load(self.write('several.toml', 'extends = "two.toml"\nnum_tiles = 4\n'))
        self.assertEqual((len(data['tiles']), data['num_tiles']), (2, 4))

    def test_inherited_relative_paths_keep_the_declaring_file_origin(self):
        parent = self.write('parents/parent.toml', f'extends = {json.dumps(str(BASE))}\nname = "parent"\n'
                            'tile = "tile.toml"\n')
        child = self.write('deeper/child/child.toml', 'extends = "../../parents/parent.toml"\nname = "child"\n')
        data, _ = load(child)
        self.assertEqual(data['tile'], str(parent.parent / 'tile.toml'))

    def test_inherited_platform_paths_agree_between_loaders(self):
        from scripts.build.components import Components
        from scripts.build.platforms import load_platform
        child = self.write('board/platform.toml', f'extends = {json.dumps(str(fixture_platform()))}\nname = "child"\n')
        platform = load_platform(child)[0]
        adapters = [resource['adapter'] for resource in platform['resources'].values() if 'adapter' in resource]
        self.assertTrue(adapters)
        for path in (platform['architecture'], *adapters):
            self.assertTrue(Path(path).is_absolute() and Path(path).is_file(), path)
        self.assertEqual(Components().load(child), platform)

    def test_errors_name_the_file_and_key(self):
        cases = (('cycle_a.toml', 'extends = "cycle_b.toml"\n', 'extends cycle'),
                 ('unknown_child.toml', f'extends = {json.dumps(str(BASE))}\nfabrik = "x"\n',
                  "unknown_child.toml: unknown key 'fabrik'"),
                 ('missing_parent.toml', 'extends = "absent.toml"\n', 'missing manifest'),
                 ('remove_missing.toml', f'extends = {json.dumps(str(BASE))}\n[peripherals]\nsensor0 = false\n',
                  'peripherals.sensor0 = false removes nothing'),
                 ('remove_without_parent.toml', '[peripherals]\nuart = false\n', 'add extends'),
                 ('bad_extends.toml', 'extends = 3\n', 'parent manifest path'))
        self.write('cycle_b.toml', 'extends = "cycle_a.toml"\n')
        bad_parent = self.write('bad_parent.toml', f'extends = {json.dumps(str(BASE))}\nfabrik = "x"\n')
        for name, text, message in cases:
            with self.subTest(name=name):
                with self.assertRaisesRegex(ValueError, message):
                    load(self.write(name, text))
        with self.assertRaisesRegex(ValueError, f'{bad_parent}: unknown key'):
            load(self.write('good_child.toml', 'extends = "bad_parent.toml"\nname = "child"\n'))

    def test_merged_soc_requires_its_keys_and_has_its_own_identity(self):
        child = self.write('child.toml', f'extends = {json.dumps(str(BASE))}\n')
        selected, parent = Layout(child, build_root=None), Layout(BASE)
        self.assertEqual(selected.name, parent.name)
        self.assertNotEqual(selected.build_root, parent.build_root)
        self.assertIn(BASE, selected.manifests)
        self.assertEqual((selected.target_clock_mhz, selected.boot_service),
                         (parent.target_clock_mhz, parent.boot_service))
        partial = self.write('partial.toml', '\n'.join(line for line in soc_text(BASE).splitlines()
                                                       if not line.startswith('target_clock_mhz')))
        with self.assertRaisesRegex(ValueError, 'missing SoC keys: target_clock_mhz'):
            Layout(partial)
        for text, message in (('boot_service = true\n', 'boot-service manifest path or false'),
                              ('boot_service = "absent.toml"\n', 'missing manifest'),
                              ('target_clock_mhz = 0\n', 'positive number'),
                              ('target_clock_mhz = true\n', 'positive number')):
            with self.subTest(text=text):
                with self.assertRaisesRegex(ValueError, message):
                    Layout(self.write('value.toml', f'extends = {json.dumps(str(BASE))}\n{text}'))
        parked = Layout(self.write('parked.toml', f'extends = {json.dumps(str(BASE))}\nboot_service = false\n'))
        self.assertIsNone(parked.boot_service)

    def test_missing_soc_or_map_has_no_fallback(self):
        with patch.dict(os.environ):
            os.environ.pop('CONFIG', None)
            with self.assertRaisesRegex(ValueError, 'Select a SoC manifest'):
                Layout()
        from scripts.firmware import build
        with self.assertRaisesRegex(ValueError, 'requires a SoC manifest'):
            build('loader', self.root)
        from scripts.build.memory import generate
        with self.assertRaisesRegex(ValueError, 'requires a memory manifest'):
            generate(self.root, {}, self.root)
        manifest = self.write('missing-map.toml', '\n'.join(
            line for line in soc_text(BASE).splitlines() if not line.startswith('memory = ')))
        with self.assertRaisesRegex(ValueError, 'missing SoC keys: memory'):
            Layout(manifest)


class ManifestPathTests(unittest.TestCase):
    """Check that moving a SoC manifest preserves its explicitly anchored inputs."""

    def test_soc_copy_and_adjacent_tile_keep_file_relative_bindings(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / 'project'
            copy_configs(root)
            for name in ('source', 'testbench', 'verification'):
                (root / name).symlink_to(ROOT / name, target_is_directory=True)
            local = root / 'local'
            local.mkdir()
            config = local / 'soc.toml'
            shutil.copyfile(fixture_path('scalar', root=root), config)
            baseline = Layout(fixture_path('scalar', root=root))
            copied = Layout(config)
            for attribute in ('tile_path', 'fabric_path', 'memory_path', 'assembly_path',
                              'files', 'test_dirs', 'soc_components', 'peripherals'):
                if attribute == 'files':
                    self.assertEqual([p for p in baseline.files if not p.is_relative_to(baseline.generated)],
                                     [p for p in copied.files if not p.is_relative_to(copied.generated)])
                else:
                    self.assertEqual(getattr(baseline, attribute), getattr(copied, attribute), attribute)
            tile = local / 'tile.toml'
            lines = ['name = "local_tile"']
            for key in ('core', 'instruction_cache', 'data_cache'):
                path = (baseline.tile_path.parent / baseline.tile[key]).resolve()
                relative = os.path.relpath(root / path.relative_to(ROOT), local)
                lines.append(f'{key} = {json.dumps(relative)}')
            tile.write_text('\n'.join(lines) + '\n')
            text = config.read_text()
            relative = os.path.relpath(root / baseline.tile_path.relative_to(ROOT), local)
            anchor = f'tile = {json.dumps(relative)}'
            self.assertEqual(text.count(anchor), 1)
            config.write_text(text.replace(anchor, 'tile = "tile.toml"'))
            selected = Layout(config)
            self.assertEqual(selected.tile_path, tile)
            self.assertEqual(selected.core_path, baseline.core_path)
            self.assertEqual(selected.cache_components, baseline.cache_components)

    def test_soc_sources_includes_and_test_dirs_are_file_relative(self):
        with tempfile.TemporaryDirectory() as directory:
            from tests.soc_inputs import soc_text
            root = Path(directory)
            (root / 'rtl').mkdir()
            (root / 'rtl/extra.sv').write_text('module extra; endmodule\n')
            (root / 'tb').mkdir()
            (root / 'tb/local_tb.sv').write_text('module local_tb; endmodule\n')
            config = root / 'soc.toml'
            text = soc_text(fixture_path('scalar'))
            self.assertNotIn('test_dirs = [', text)
            text = ('files = ["rtl/extra.sv"]\ninclude_dirs = ["rtl"]\n'
                    'test_dirs = ["tb"]\n' + text)
            config.write_text(text)
            selected = Layout(config)
            self.assertIn(root / 'rtl/extra.sv', selected.files)
            self.assertIn(root / 'rtl', selected.include_dirs)
            self.assertEqual(selected.bench('local_tb.sv'), root / 'tb/local_tb.sv')


if __name__ == '__main__':
    unittest.main()
