"""Check ELF ranges and the word mask used by Spike final-RAM comparisons.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_unchecked_memory
"""
from tests.soc_inputs import fixture_path
import os
from pathlib import Path
import shutil
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from verification import program_io


class UncheckedMemoryTests(unittest.TestCase):
    """Check that the ELF's unchecked range masks exactly the intended RAM words."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.work = Path(temporary.name)
        self.mask = self.work / 'spike.mask'
        self.layout = program_io.Layout(fixture_path('scalar'), build_root=self.work / 'layout')
        self.ram = self.layout.memory

    def link_and_mask(self, name, source, **options):
        gcc = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'
        if not shutil.which(gcc):
            self.skipTest('RISC-V GCC unavailable')
        program = self.work / name
        program.write_text(source)
        program_io.prepare_program(program, self.work, layout=self.layout, **options)
        program_io.write_reference_mask(self.work, layout=self.layout)
        return self.mask.read_text().splitlines()

    def test_flat_image_masks_only_words_in_the_aligned_range(self):
        source = 'nop\n.bss\n.space 1\n.section .unchecked.sample,"aw",@nobits\n.space 5\n'
        mask = self.link_and_mask('sample.S', source)
        self.assertEqual(mask, ['1', '1', '0', '0'] + ['1'] * (self.ram['ram_bytes'] // 4 - 4))
        self.assertEqual((self.work / 'program.bin').stat().st_size, 4)

    def test_empty_ram_linked_range_compares_every_word(self):
        mask = self.link_and_mask('empty.c', 'void benchmark_main(void) {}\n')
        self.assertEqual(mask, ['1'] * (self.ram['ram_bytes'] // 4))

    def test_invalid_symbol_ranges_are_rejected(self):
        for start, end, message in ((2, 4, 'word aligned'), (8, 4, 'installed RAM'),
                                    (0, self.ram['ram_bytes'] + 4, 'installed RAM')):
            base = self.ram["ram_base"]
            symbols = f'{base + start:x} B __unchecked_start\n{base + end:x} B __unchecked_end\n'
            with self.subTest(start=start, end=end), \
                    patch.object(program_io.subprocess, 'check_output', return_value=symbols), \
                    self.assertRaisesRegex(ValueError, message):
                program_io.write_reference_mask(self.work, layout=self.layout)

    def test_only_unmasked_mismatches_are_reported(self):
        actual = self.work / 'rtl.hex'
        expected = self.work / 'spike.hex'
        expected.write_text('11111111\n22222222\n')
        self.mask.write_text('0\n1\n')
        layout = SimpleNamespace(memory={**self.ram, 'ram_bytes': 8})
        actual.write_text('aaaaaaaa\n22222222\n')
        self.assertEqual(program_io.compare_memory(actual, expected, self.mask, layout=layout), [])
        actual.write_text('aaaaaaaa\nbbbbbbbb\n')
        address = self.ram['ram_base'] + 4
        self.assertEqual(program_io.compare_memory(actual, expected, self.mask, layout=layout),
                         [f'memory 0x{address:08x}: RTL=0xbbbbbbbb, Spike=0x22222222'])
