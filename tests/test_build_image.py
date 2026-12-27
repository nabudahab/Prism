"""Check ROM/RAM linking, byte order, capacity checks and failed-build preservation.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_build_image"""
import os
import runpy
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
import tomllib
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from tests.soc_inputs import fixture_input, fixture_path
ROOT = Path(__file__).resolve().parents[1]
GCC = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'
MEMORY = fixture_input('scalar', 'memory')


def compiler_layout(directory, march, abi):
    from scripts.build.memory import generate

    generated = directory / 'generated'
    generated.mkdir()
    _, memory = generate(ROOT, {'memory': str(MEMORY)}, generated, rtl=False)
    (generated / 'runtime.ld').write_text('STACK_SIZE = 512;\n')
    return SimpleNamespace(memory=memory, generated=generated,
                           software_target={'compiler': {'march': march, 'abi': abi}})


class BuildImageTests(unittest.TestCase):
    """Link and pad images while preserving an existing output on validation failure."""

    def setUp(self):
        self.memory = tomllib.loads(MEMORY.read_text())

    def test_word_formatting_import_does_not_select_hardware(self):
        with patch('scripts.build.layout.Layout', side_effect=AssertionError('unexpected hardware selection')):
            module = runpy.run_path(str(ROOT / 'scripts/build_image.py'))
            self.assertEqual(module['word_image'](b'\x13\x00\x00\x00', 8, 0),
                             '00000013\n00000000\n')

    def test_partial_word_uses_zero_bytes_before_the_fill_words(self):
        from scripts import build_image, firmware

        for formatter in (build_image.word_image, firmware.word_image):
            with self.subTest(formatter=formatter):
                self.assertEqual(formatter(bytes.fromhex('0123456789ab'), 16, 0x13),
                                 '67452301\n0000ab89\n00000013\n00000013\n')
                self.assertEqual(formatter(bytes.fromhex('01234567'), 4, 0x13), '67452301\n')

    def invoke(self, source_text, region, output_text=None, *, march='rv32i'):
        with tempfile.TemporaryDirectory(prefix="riscy-image-test-") as folder:
            source, output = Path(folder) / "input.S", Path(folder) / "output.mem"
            source.write_text(source_text)
            if output_text is not None:
                output.write_text(output_text)
            result = subprocess.run([sys.executable, ROOT / "scripts/build_image.py", source,
                                     "--region", region, "--output", output,
                                     *(("--march", march) if march else ())],
                                    env={**os.environ, 'CONFIG': str(fixture_path('scalar'))},
                                    capture_output=True, text=True)
            image = output.read_text() if output.exists() else None
            return result, image

    def test_standalone_cli_requires_march(self):
        result, image = self.invoke(".global _start\n_start: nop\n", "rom", march=None)
        self.assertEqual(result.returncode, 2)
        self.assertIn('--march', result.stderr)
        self.assertIsNone(image)

    @unittest.skipUnless(shutil.which(GCC), 'RISC-V GCC unavailable')
    def test_library_uses_layout_march_and_abi(self):
        from scripts.build_image import build

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            layout = compiler_layout(root, 'rv32if_zicsr', 'ilp32f')
            source = root / 'input.S'
            source.write_text('.global _start\n_start: fadd.s fa0, fa0, fa1\n')
            elf = root / 'image.elf'
            build(source, root / 'image.mem', 'rom', selected_layout=layout, elf_output=elf)
            # ELF32 e_flags bits 1–2 encode the floating-point ABI. 0x2 is single precision.
            self.assertEqual(int.from_bytes(elf.read_bytes()[36:40], 'little') & 0x6, 0x2)

    @unittest.skipUnless(shutil.which(GCC), 'RISC-V GCC unavailable')
    def test_composition_rom_assembles_for_rv32e(self):
        from scripts.build.system_tests import composition_images
        from scripts.build_image import build

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            layout = compiler_layout(root, 'rv32e', 'ilp32e')
            spec = SimpleNamespace(socs=[SimpleNamespace(name='fixture')])
            with patch('scripts.build_image.build', wraps=build) as assemble:
                roms, _ = composition_images(spec, {'fixture': layout}, root)
            self.assertEqual(assemble.call_args.kwargs['march'], 'rv32e')
            self.assertEqual(len(roms['fixture'].read_text().splitlines()), layout.memory['rom_bytes'] // 4)

    @unittest.skipUnless(shutil.which(GCC), 'RISC-V GCC unavailable')
    def test_program_preparation_uses_the_layout_abi(self):
        from verification import program_io

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            layout = compiler_layout(root, 'rv32if_zicsr', 'ilp32f')
            source = root / 'input.S'
            source.write_text('fadd.s fa0, fa0, fa1\n')
            work = root / 'work'
            program_io.prepare_program(source, work, layout=layout)
            # ELF32 e_flags bits 1–2 encode the floating-point ABI. 0x2 is single precision.
            self.assertEqual(int.from_bytes((work / 'program.elf').read_bytes()[36:40], 'little') & 0x6, 0x2)

    @unittest.skipUnless(shutil.which(GCC), 'RISC-V GCC unavailable')
    def test_rom_link_address_and_padding(self):
        result, image = self.invoke(".global _start\n_start: .word target\ntarget: .word 0x12345678\n", "rom")
        self.assertEqual(result.returncode, 0, result.stderr)
        words = image.splitlines()
        self.assertEqual(len(words), self.memory['rom_bytes'] // 4)
        self.assertEqual(words[:3], [f"{self.memory['rom_base'] + 4:08x}", "12345678", "00000013"])

    @unittest.skipUnless(shutil.which(GCC), 'RISC-V GCC unavailable')
    def test_ram_link_address_and_partial_word(self):
        result, image = self.invoke(".global _start\n_start: .word target\n.section .rodata\ntarget: .byte 0xab\n", "ram")
        self.assertEqual(result.returncode, 0, result.stderr)
        words = image.splitlines()
        self.assertEqual(len(words), self.memory['ram_bytes'] // 4)
        self.assertEqual(words[:3], [f"{self.memory['ram_base'] + 4:08x}", "000000ab", "00000000"])

    @unittest.skipUnless(shutil.which(GCC), 'RISC-V GCC unavailable')
    def test_oversize_rejected_preserves_existing_image(self):
        source = f".global _start\n_start: .space {self.memory['rom_bytes'] + 4}\n"
        result, image = self.invoke(source, "rom", "keep me\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(image, "keep me\n")

    @unittest.skipUnless(shutil.which(GCC), 'RISC-V GCC unavailable')
    def test_rom_bss_uses_ram_without_expanding_image(self):
        result, image = self.invoke(".global _start\n_start: nop\n.bss\n.space 4\n", "rom")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(image.splitlines()), self.memory['rom_bytes'] // 4)

    @unittest.skipUnless(shutil.which(GCC), 'RISC-V GCC unavailable')
    def test_rom_data_runs_in_ram(self):
        """The ROM image stores initialized data while its linked address refers to RAM."""
        result, image = self.invoke(
            ".global _start\n_start: .word value\n.data\nvalue: .word 0x12345678\n", "rom")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(image.splitlines()[:2], [f"{self.memory['ram_base']:08x}", "12345678"])

    @unittest.skipUnless(shutil.which(GCC), 'RISC-V GCC unavailable')
    def test_nonbase_entry_rejected(self):
        result, image = self.invoke("nop\n.global _start\n_start: nop\n", "rom")
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(image)


if __name__ == "__main__":
    unittest.main()
