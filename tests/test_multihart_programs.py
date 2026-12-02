"""Compile multihart workloads against their generated hardware contracts.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_multihart_programs
"""
import os
from pathlib import Path
import shutil
import tempfile
import unittest


from tests.soc_inputs import fixture_path, fixture_tile
from scripts.build.layout import Layout
from scripts.firmware import build

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                     'RISC-V GCC unavailable')
class MultihartProgramTests(unittest.TestCase):
    """Compile RAM workloads for the installed ISA and hart count."""

    def test_singlecycle_multihart_workloads_link_without_m_hardware(self):
        with tempfile.TemporaryDirectory(prefix='prism-singlecycle-programs-') as directory:
            output = Path(directory)
            tile = output / 'tile.toml'
            tile.write_text('name = "singlecycle_coherent"\n'
                            f'core = "{fixture_tile("cacheless", "core")}"\n'
                            f'instruction_cache = "{fixture_tile("scalar", "instruction_cache")}"\n'
                            f'data_cache = "{fixture_tile("scalar", "data_cache")}"\n')
            config = output / 'soc.toml'
            config.write_text(f'extends = "{fixture_path("coherent_pair")}"\ntile = "tile.toml"\n')
            selected = Layout(config, build_root=output / 'layout')
            for program in ('verification/programs/coherent_dual.c',
                            'verification/programs/coherent_litmus.c', 'benchmarks/parallel.c'):
                with self.subTest(program=program):
                    result = build('app', output / Path(program).stem, ROOT / program,
                                   selected_layout=selected)
                    self.assertEqual(result['compiler']['march'], selected.software_target['compiler']['march'])
                    self.assertGreater(result['bytes'], 0)

    def test_parallel_and_litmus_link_for_three_harts(self):
        with tempfile.TemporaryDirectory(prefix='prism-parallel-count-') as directory:
            output = Path(directory)
            count = 3
            config = output / f'soc{count}.toml'
            config.write_text(f'extends = "{fixture_path("coherent_pair")}"\nnum_tiles = {count}\n')
            selected = Layout(config, build_root=output / f'layout{count}')
            application = output / f'app{count}'
            result = build('app', application, ROOT / 'benchmarks/parallel.c', selected_layout=selected)
            self.assertGreater(result['bytes'], 0)
            litmus = build('app', output / f'litmus{count}', ROOT / 'verification/programs/coherent_litmus.c',
                           selected_layout=selected)
            self.assertGreater(litmus['bytes'], 0)


if __name__ == '__main__':
    unittest.main()
