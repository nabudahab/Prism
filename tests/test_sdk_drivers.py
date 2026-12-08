"""Check that software targets carry the drivers of their register layouts and that the drivers compile.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_sdk_drivers"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import tomllib
import unittest

from tests.soc_inputs import fixture_input
from scripts.build.registers import copy_map, drivers
from scripts.software_target import DRIVER_HEADER, export

ROOT = Path(__file__).resolve().parents[1]
GCC = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'


class DriverExportTests(unittest.TestCase):
    """Export the drivers each mapped register layout declares, and only those."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.map = self.root / 'memory.toml'
        copy_map(fixture_input('scalar', 'memory'), self.map)
        self.output = self.root / 'generated'
        regions = tomllib.loads(self.map.read_text())['mmio']['regions']
        self.layouts = list(dict.fromkeys(self.root / region['registers'] for region in regions.values()
                                          if 'registers' in region))
        self.with_drivers = [path for path in self.layouts if drivers(path)]
        self.assertTrue(self.with_drivers, 'the supplied map binds no layout with drivers')

    def test_export_copies_each_layouts_drivers_and_includes_their_headers(self):
        target = export(self.map, 'rv32i_zicsr', self.output)
        expected = [path for layout in self.layouts for path in drivers(layout)]
        self.assertEqual(target['drivers'], [path.name for path in expected])
        for path in expected:
            self.assertEqual((self.output / path.name).read_bytes(), path.read_bytes())
            self.assertIn(str(path), target['inputs'])
        self.assertEqual(re.findall(r'#include "([^"]+)"', (self.output / DRIVER_HEADER).read_text()),
                         [path.name for path in expected if path.suffix == '.h'])
        sources = [str(self.output / path.name) for path in expected if path.suffix == '.c']
        self.assertEqual(target['runtime']['sources'][-len(sources):] if sources else [], sources)

    def test_reexport_deletes_drivers_a_layout_no_longer_declares(self):
        export(self.map, 'rv32i_zicsr', self.output)
        layout = self.with_drivers[0]
        removed = [path.name for path in drivers(layout)]
        text = layout.read_text()
        line = re.search(r'^drivers = .*\n', text, re.M)
        self.assertIsNotNone(line)
        layout.write_text(text.replace(line[0], ''))
        target = export(self.map, 'rv32i_zicsr', self.output)
        header = (self.output / DRIVER_HEADER).read_text()
        for name in removed:
            self.assertFalse((self.output / name).exists(), name)
            self.assertNotIn(name, target['drivers'])
            self.assertNotIn(f'"{name}"', header)
            self.assertNotIn(str(self.output / name), target['runtime']['sources'])

    def declare(self, layout, names):
        text = layout.read_text()
        line = re.search(r'^drivers = .*\n', text, re.M)
        declaration = 'drivers = [' + ', '.join(json.dumps(name) for name in names) + ']\n'
        if line:
            text = text.replace(line[0], declaration)
        else:
            anchor = re.search(r'^name = .*\n', text, re.M)
            self.assertIsNotNone(anchor)
            text = text.replace(anchor[0], anchor[0] + declaration)
        layout.write_text(text)

    def test_conflicting_missing_and_non_c_drivers_are_rejected(self):
        self.assertGreater(len(self.layouts), 1)
        first, second = self.layouts[:2]
        (self.root / 'shared').mkdir()
        for name in ('shared.h', 'prism_memory_map.h', 'notes.txt'):
            (self.root / 'shared' / name).write_text('/* fixture */\n')
        cases = (
            ([('first', '../shared/shared.h'), ('second', '../shared/shared.h')], 'must be unique'),
            ([('first', '../shared/prism_memory_map.h')], 'must be unique'),
            ([('first', '../shared/absent.h')], 'missing or non-C'),
            ([('first', '../shared/notes.txt')], 'missing or non-C'),
        )
        texts = {path: path.read_text() for path in (first, second)}
        for declarations, message in cases:
            with self.subTest(declarations=declarations):
                for path, text in texts.items():
                    path.write_text(text)
                for owner, name in declarations:
                    self.declare(first if owner == 'first' else second, [name])
                with self.assertRaisesRegex(ValueError, message):
                    export(self.map, 'rv32i_zicsr', self.output)


@unittest.skipUnless(shutil.which(GCC), 'RISC-V GCC unavailable')
class DriverCompileTests(unittest.TestCase):
    """Compile every supplied driver and the driver examples against the supplied map."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.map = self.root / 'memory.toml'
        copy_map(fixture_input('scalar', 'memory'), self.map)

    def test_headers_compile_as_c_and_cpp_and_sources_compile_cleanly(self):
        output = self.root / 'generated'
        target = export(self.map, 'rv32imac_zicsr_zifencei', output)
        unit = self.root / 'all.c'
        unit.write_text(f'#include "{DRIVER_HEADER}"\n#include "trap.h"\n')
        flags = ['-Wall', '-Wextra', '-Werror', '-pedantic', '-march=rv32imac_zicsr_zifencei', '-mabi=ilp32',
                 '-ffreestanding', '-c', '-I', str(output), '-o', os.devnull]
        for language in (['-x', 'c', '-std=c11'], ['-x', 'c++', '-std=c++17']):
            with self.subTest(language=language):
                result = subprocess.run([GCC, *language, *flags, str(unit)], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
        for name in target['drivers']:
            if name.endswith('.c'):
                with self.subTest(source=name):
                    result = subprocess.run([GCC, '-std=c11', *flags, str(output / name)],
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)

    @unittest.skipUnless(shutil.which('make'), 'make unavailable')
    def test_driver_examples_build_with_the_make_starter(self):
        environment = {key: value for key, value in os.environ.items()
                       if key not in ('MAKEFLAGS', 'MAKELEVEL', 'MFLAGS')}
        for example in ('drivers', 'driver_exercises'):
            with self.subTest(example=example):
                project = self.root / example
                project.mkdir()
                shutil.copyfile(ROOT / 'examples' / example / 'main.c', project / 'main.c')
                (project / 'Makefile').write_text('include $(PRISM_ROOT)/examples/standalone/Makefile\n')
                result = subprocess.run(['make', '-C', project, f'PRISM_ROOT={ROOT}', f'MEMORY_MAP={self.map}',
                                         'MARCH=rv32imac_zicsr_zifencei'],
                                        env=environment, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue((project / 'build/program.elf').is_file())


if __name__ == '__main__':
    unittest.main()
