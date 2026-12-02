"""Keep toolchain failures actionable without masking ordinary compile errors."""
import os
from pathlib import Path
import subprocess
import shutil
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch

from scripts import firmware
from tests.soc_inputs import fixture_path
from scripts.build.layout import Layout


class CompilerDiagnosticTests(unittest.TestCase):
    """Check linker permissions and error reporting for failed firmware builds."""

    @unittest.skipUnless(shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                         'RISC-V GCC unavailable')
    def test_verification_linkers_separate_executable_and_writable_segments(self):
        from verification.program_io import prepare_program

        sources = {
            'main.c': ('volatile unsigned seed = 17;\nvolatile unsigned result;\n'
                       'void benchmark_main(void) { result = seed + 3; }\n'),
            'main.S': ('.global _start\n_start:\n    wfi\n'
                       '.data\n.word 17\n.bss\n.space 4\n'),
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            layout = Layout(fixture_path('scalar'), build_root=root / 'layout')
            with patch.dict(os.environ, PRISM_VERIFY_ROOT=str(root / 'store')):
                for name, source in sources.items():
                    with self.subTest(source=name):
                        program = root / name
                        program.write_text(source)
                        output = root / program.suffix[1:]
                        prepare_program(program, output, layout=layout)
                        data = (output / 'program.elf').read_bytes()
                        offset = int.from_bytes(data[28:32], 'little')  # ELF32 e_phoff
                        size, count = struct.unpack_from('<HH', data, 42)  # e_phentsize, e_phnum
                        flags = set()
                        for index in range(count):
                            kind, _, _, _, _, memory_bytes, permissions, _ = struct.unpack_from(
                                '<IIIIIIII', data, offset + index * size)
                            if kind == 1 and memory_bytes:  # PT_LOAD with a nonempty memory extent
                                flags.add(permissions)
                        self.assertEqual(flags, {5, 6})  # PF_R|PF_X, PF_R|PF_W
                        self.assertNotIn('RWX', (output / 'assemble.log').read_text())

    def test_program_compilation_uses_the_same_diagnostic_and_keeps_ordinary_errors(self):
        from verification.program_io import prepare_program

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            layout = Layout(fixture_path('scalar'), build_root=root / 'layout')
            program = root / 'main.c'
            program.write_text('int main(void) { return 0; }\n')
            prefix = str(root / 'broken-')
            gcc = Path(prefix + 'gcc')
            for diagnostic in ('internal compiler error: segmentation fault',
                               "cannot execute 'cc1': No such file or directory",
                               'undefined reference to missing_function'):
                with self.subTest(diagnostic=diagnostic):
                    gcc.write_text('#!' + sys.executable + '\nimport sys\n'
                                   f'print({diagnostic!r}, file=sys.stderr)\nsys.exit(1)\n')
                    gcc.chmod(0o755)
                    output = root / 'program'
                    exception = RuntimeError if 'undefined reference' in diagnostic else ValueError
                    message = 'Command failed' if exception is RuntimeError else 'CROSS_COMPILE.*xPack GCC'
                    with patch.dict(os.environ, CROSS_COMPILE=prefix,
                                    PRISM_VERIFY_ROOT=str(root / 'store')), \
                            self.assertRaisesRegex(exception, message):
                        prepare_program(program, output, layout=layout)
                    self.assertEqual((output / 'assemble.log').read_text(), diagnostic + '\n')

    def test_failed_compilers_keep_their_log_and_do_not_leave_an_image(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            layout = Layout(fixture_path('scalar'), build_root=root / 'layout')
            output = root / 'loader'
            output.mkdir()
            for diagnostic in ('internal compiler error: segmentation fault',
                               "cannot execute 'cc1': No such file or directory",
                               'Image exceeds available memory',
                               'undefined reference to missing_function'):
                with self.subTest(diagnostic=diagnostic):
                    for name in ('program.elf', 'program.bin', 'build.json', 'boot_rom.mem'):
                        (output / name).write_text('stale')

                    def fail(command, **options):
                        options['stdout'].write(diagnostic + '\n')
                        raise subprocess.CalledProcessError(1, command)

                    if 'Image exceeds' in diagnostic:
                        exception, message = ValueError, 'boot service must fit'
                    elif 'undefined reference' in diagnostic:
                        exception, message = subprocess.CalledProcessError, 'returned non-zero'
                    else:
                        exception, message = ValueError, 'CROSS_COMPILE.*xPack GCC'
                    with patch.object(firmware.subprocess, 'run', side_effect=fail), \
                            self.assertRaisesRegex(exception, message):
                        firmware.build('loader', output, clock_hz=100_000_000, peripheral_hz=100_000_000,
                                       selected_layout=layout)
                    self.assertEqual((output / 'build.log').read_text(), diagnostic + '\n')
                    for name in ('program.elf', 'program.bin', 'build.json', 'boot_rom.mem'):
                        self.assertFalse((output / name).exists())


if __name__ == '__main__':
    unittest.main()
