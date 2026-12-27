"""Validate standalone ISA/map/runtime exports, the Make example that uses them, and uploader bounds.

A SoC whose harts implement different ISAs exports each hart's profile, and a
function compiled for one hart's profile uses instructions the common profile lacks.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_software_target"""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import io
import json
import os
import re
import shutil
import struct
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import tomllib
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from tests.soc_inputs import fixture_input, fixture_path
from scripts.build import isa
from scripts.build.manifests import write_changed
from scripts.build.software import runtime_profile
from scripts.software_target import export, read_target
from scripts.build.registers import copy_map
from scripts import uart_upload
from tests.test_uart_upload import elf

ROOT = Path(__file__).resolve().parents[1]


class SoftwareTargetTests(unittest.TestCase):
    """Export standalone firmware inputs and validate uploads against their RAM allocation."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.map = self.directory / 'memory.toml'
        copy_map(fixture_input('scalar', 'memory'), self.map)
        self.output = self.directory / 'generated'

    def test_changed_file_is_published_whole(self):
        path = self.output / 'header.h'
        write_changed(path, 'first')
        with path.open('rb') as reader:
            write_changed(path, b'second')
            self.assertEqual(reader.read(), b'first')
        published = path.stat()
        write_changed(path, 'second')
        self.assertEqual(path.stat().st_ino, published.st_ino)
        self.assertEqual(path.stat().st_mtime_ns, published.st_mtime_ns)
        self.assertEqual(path.read_bytes(), b'second')

    def test_concurrent_writers_publish_independent_files(self):
        path = self.output / 'header.h'
        ready = threading.Barrier(2, timeout=5)
        replace = Path.replace

        def publish(source, destination):
            ready.wait()
            return replace(source, destination)

        with patch.object(Path, 'replace', publish), ThreadPoolExecutor(2) as pool:
            first = pool.submit(write_changed, path, 'first')
            second = pool.submit(write_changed, path, 'second')
            self.assertEqual(first.result(), path)
            self.assertEqual(second.result(), path)
        self.assertIn(path.read_text(), ('first', 'second'))
        self.assertEqual(list(self.output.iterdir()), [path])

    def test_inherited_map_parent_is_a_target_input(self):
        child = self.directory / 'child/memory.toml'
        child.parent.mkdir()
        child.write_text('extends = "../memory.toml"\nram_bytes = 0x20000\n')
        parent = str(self.map.resolve())
        first = export(child, 'rv32i_zicsr', self.output)
        self.assertIn(str(child.resolve()), first['inputs'])
        self.assertIn(parent, first['inputs'])
        self.map.write_text(self.map.read_text() + '# Parent edit\n')
        second = export(child, 'rv32i_zicsr', self.output)
        self.assertNotEqual(first['inputs'][parent], second['inputs'][parent])

    def test_exports_without_rtl_or_cpu_configuration(self):
        target = export(self.map, 'rv32i_zicsr', self.output)
        self.assertEqual(target['compiler'], {'march': 'rv32i_zicsr', 'abi': 'ilp32'})
        self.assertEqual(target['memory_map']['storage']['ram']['base'], 0x80000000)
        self.assertFalse((self.output / 'memory_layout.vh').exists())
        self.assertNotIn('soc', target)
        self.assertNotIn('board', target)
        for path in target['artifacts'].values():
            self.assertTrue(Path(path).is_file())
        subprocess.run([sys.executable, '-c',
            'import sys; from scripts.software_target import export; '
            f'export({str(self.map)!r}, "rv32i_zicsr", {str(self.output)!r}); '
            'assert "scripts.build.layout" not in sys.modules; '
            # The PlatformIO SDK ships software_target.py without the SoC build modules.
            'assert "scripts.build.software" not in sys.modules'], cwd=ROOT, check=True)

    def test_map_only_hart_count_controls_linker_and_header(self):
        script = ROOT / 'scripts/software_target.py'
        command = [sys.executable, script, '--march', 'rv32i', '--memory-map', self.map,
                   '--output', self.output]
        subprocess.run([*command, '--hart-count', '2'], check=True, capture_output=True)
        target = read_target(self.output / 'software-target.json')
        self.assertEqual(target['hart_count'], 2)
        self.assertEqual(target['memory_map']['hart_count'], 2)
        self.assertIn('#define PRISM_HART_COUNT 0x00000002',
                      (self.output / 'prism_memory_map.h').read_text())
        self.assertIn('NUM_HARTS = 2;', (self.output / 'memory.ld').read_text())
        # A standalone target runs its march on every hart.
        self.assertEqual([hart['march'] for hart in target['harts']], ['rv32i', 'rv32i'])
        harts = (self.output / 'prism_harts.h').read_text()
        makefile = (self.output / 'compiler.mk').read_text()
        for hart in range(2):
            self.assertIn(f'#define PRISM_HART{hart}_MARCH "rv32i"', harts)
            self.assertIn(f'#define PRISM_HART{hart}_MISA 0x{(1 << 30) | (1 << 8):08x}u', harts)
            self.assertIn(f'PRISM_HART{hart}_MARCH := rv32i\n', makefile)
        self.assertNotIn('PRISM_HART_COUNT', harts)
        values = tomllib.loads(self.map.read_text())
        stack = tomllib.loads((ROOT / 'boot/runtime.toml').read_text())['stack_bytes']
        capacity = values['ram_bytes'] - 2 * stack
        self.assertEqual(target['runtime']['stack_bytes'], stack)
        gcc = shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc')
        if gcc:
            source = self.directory / 'app.c'
            source.write_text('int main(void) { return 0; }\n')
            elf_path = self.directory / 'app.elf'
            subprocess.run([gcc, '-march=rv32i', '-mabi=ilp32', '-mno-relax', '-nostdlib',
                            '-I' + str(self.output), '-L' + str(self.output),
                            '-T', str(self.output / 'linker.ld'), str(source),
                            *target['runtime']['sources'], '-o', str(elf_path)],
                           check=True, capture_output=True)
            image = uart_upload.load_image(elf_path, values['ram_base'], capacity)
            self.assertEqual(struct.unpack_from('<I', image, 16)[0],
                             values['ram_base'] + capacity)
        rejected = subprocess.run([sys.executable, script, '--soc', fixture_path('coherent_pair'),
                                   '--hart-count', '2', '--output', self.output],
                                  capture_output=True, text=True)
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn('remove --hart-count', rejected.stderr)
        for count in (0, -1, True, 1.5, '2'):
            with self.subTest(count=count), self.assertRaisesRegex(ValueError, 'hart_count'):
                export(self.map, 'rv32i', self.output, hart_count=count)
        with self.assertRaisesRegex(ValueError, 'stack_bytes'):
            export(self.map, 'rv32i', self.output, hart_count=values['ram_bytes'] // stack)
        anchor = f'ram_bytes = {values["ram_bytes"]}'
        text = self.map.read_text()
        self.assertEqual(text.count(anchor), 1)
        self.map.write_text(text.replace(anchor, f'ram_bytes = {64 * stack}'))
        # Map-only inputs describe software allocation, not a controller's capacity.
        target = export(self.map, 'rv32i', self.output, hart_count=33)
        self.assertEqual(target['hart_count'], 33)

    def test_map_and_isa_changes_are_explicit_and_export_is_incremental(self):
        export(self.map, 'rv32i_zicsr', self.output)
        paths = list(self.output.iterdir())
        previous = {p.name: p.stat().st_mtime_ns for p in paths}
        export(self.map, 'rv32i_zicsr', self.output)
        self.assertEqual(previous, {p.name: p.stat().st_mtime_ns for p in paths})
        self.map.write_text(self.map.read_text().replace('ram_base = 0x80000000', 'ram_base = 0xa0000000'))
        target = export(self.map, 'rv32im_zicsr', self.output)
        self.assertEqual(target['compiler']['march'], 'rv32im_zicsr')
        self.assertEqual(target['memory_map']['storage']['ram']['base'], 0xa0000000)
        self.assertIn('0xa0000000', (self.output / 'memory.ld').read_text())

    @unittest.skipUnless(shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                         'RISC-V GCC unavailable')
    def test_exported_startup_and_linker_separate_data_load_and_run_copies(self):
        target = export(self.map, 'rv32i', self.output)
        source = self.directory / 'app.c'
        source.write_text('volatile unsigned value = 0x12345678;\n'
                          'volatile unsigned cleared;\nint main(void) { return value + cleared; }\n')
        elf_path = self.directory / 'app.elf'
        gcc = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'
        command = [gcc, '-march=rv32i', '-mabi=ilp32', '-msmall-data-limit=0', '-mno-relax',
                   '-nostdlib', '-I' + str(self.output), '-L' + str(self.output),
                   '-T', str(self.output / 'linker.ld'), str(source),
                   *target['runtime']['sources'], '-o', str(elf_path)]
        subprocess.run(command, check=True, capture_output=True)
        image = uart_upload.load_image(elf_path, 0x80000000, 65536 - 2048)
        header = struct.unpack_from('<9I', image)
        self.assertEqual(header[5], struct.unpack_from('<I', elf_path.read_bytes(), 24)[0])
        self.assertGreaterEqual(header[2], header[1] + 4)
        self.assertEqual(image[-4:], bytes.fromhex('78563412'))
        source.write_text('volatile char large[36000] = {1};\nint main(void) { return large[0]; }\n')
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('exceeds available memory', result.stderr)

    @unittest.skipUnless(shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                         'RISC-V GCC unavailable')
    def test_aligned_globals_stay_clear_of_the_load_copy(self):
        # Startup copies upward from the load copy, so an overlap overwrites initializers it has yet to read.
        target = export(self.map, 'rv32i', self.output)
        source = self.directory / 'app.c'
        elf_path = self.directory / 'app.elf'
        prefix = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-')
        for alignment in (4, 8, 16, 64):
            for words in range(1, 5):
                with self.subTest(alignment=alignment, constant_words=words):
                    source.write_text(f'const volatile unsigned constants[{words}] = {{1}};\n'
                                      'volatile unsigned small = 0x11223344;\n'
                                      f'volatile unsigned big __attribute__((aligned({alignment}))) = 0x55667788;\n'
                                      'int main(void) { return constants[0] + small + big; }\n')
                    subprocess.run([prefix + 'gcc', '-march=rv32i', '-mabi=ilp32', '-msmall-data-limit=0',
                                    '-mno-relax', '-nostdlib', '-I' + str(self.output), '-L' + str(self.output),
                                    '-T', str(self.output / 'linker.ld'), str(source),
                                    *target['runtime']['sources'], '-o', str(elf_path)],
                                   check=True, capture_output=True)
                    listing = subprocess.run([prefix + 'nm', elf_path], check=True, capture_output=True, text=True)
                    symbols = {name: int(address, 16) for address, _, name in
                               (line.split() for line in listing.stdout.splitlines())}
                    self.assertLessEqual(symbols['__image_end'], symbols['__data_start'])
                    self.assertEqual(symbols['__image_end'] - symbols['__data_load'],
                                     symbols['__data_end'] - symbols['__data_start'])
                    self.assertEqual(symbols['big'] % alignment, 0)

    @unittest.skipUnless(shutil.which('make') and
                         shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                         'make or RISC-V GCC unavailable')
    def test_make_example_links_compiler_calls_and_rebuilds_when_its_inputs_change(self):
        project = self.directory / 'project'
        project.mkdir()
        # The project passes a define into the shared Makefile, as examples/gpio_leds does.
        (project / 'Makefile').write_text('DIVISOR ?= 12345\nCPPFLAGS += -DDIVISOR=$(DIVISOR)u\n'
                                          'include $(PRISM_ROOT)/examples/standalone/Makefile\n')
        # On RV32 a run-time 64-bit division calls libgcc's __udivdi3, the
        # structure copy calls memcpy and the array initializer calls memset.
        (project / 'main.c').write_text('#include <stdint.h>\nvolatile uint64_t value = 0x123456789ull;\n'
                                        'struct block { uint32_t words[64]; } from, to;\n'
                                        'int main(void) { uint32_t zeros[64] = {0}; to = from;\n'
                                        '__asm__ volatile ("" :: "r"(zeros) : "memory");\n'
                                        'value /= DIVISOR; for (;;) {} }\n')
        (project / 'helper.c').write_text('int helper(void) { return 17; }\n')
        environment = {key: value for key, value in os.environ.items()
                       if key not in ('MAKEFLAGS', 'MAKELEVEL', 'MFLAGS')}
        prefix = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-')
        object_path = project / 'build/main.c.o'
        elf_path = project / 'build/program.elf'

        def make(*options):
            return subprocess.run(['make', '-C', project, f'PRISM_ROOT={ROOT}', f'MEMORY_MAP={self.map}',
                                   *options], env=environment, capture_output=True, text=True)

        def build(*options):
            result = make(*options)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            return object_path.stat().st_mtime_ns, elf_path.stat().st_mtime_ns, elf_path.read_bytes()

        def symbols():
            return subprocess.run([prefix + 'nm', elf_path], check=True, capture_output=True, text=True).stdout.split()

        first = build()
        self.assertTrue({'__udivdi3', 'memcpy', 'memset'} <= set(symbols()))
        self.assertEqual(build(), first, 'unchanged inputs rebuilt')
        defined = build('DIVISOR=777')
        self.assertTrue(all(new != old for new, old in zip(defined, first)), 'define change did not rebuild')
        changed = build('DIVISOR=777', 'MARCH=rv32im_zicsr_zifencei')
        self.assertTrue(all(new != old for new, old in zip(changed, defined)), 'ISA change did not rebuild')
        self.assertIn('helper', symbols())
        (project / 'helper.c').unlink()
        build('DIVISOR=777', 'MARCH=rv32im_zicsr_zifencei')
        self.assertNotIn('helper', symbols())
        # clean deletes generated files that other goals read during parsing.
        result = make('clean', 'all')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Run make clean separately, then make all', result.stderr)
        self.assertTrue(elf_path.exists())
        self.assertEqual(make('clean').returncode, 0)
        self.assertFalse((project / 'build').exists())

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_soc_option_exports_that_soc_isa_and_harts(self):
        script = ROOT / 'scripts/software_target.py'
        subprocess.run([sys.executable, script, '--soc', fixture_path('populated_pair'), '--output', self.output],
                       check=True, capture_output=True)
        target = json.loads((self.output / 'software-target.json').read_text())
        self.assertEqual(target['compiler'], {'march': 'rv32imac_zicsr_zifencei', 'abi': 'ilp32'})
        self.assertEqual(target['hart_count'], 2)
        result = subprocess.run([sys.executable, script, '--soc', fixture_path('populated_pair'), '--march',
                                 'rv32i', '--output', self.output], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('remove --march', result.stderr)

    @unittest.skipUnless(shutil.which('verilator') and
                         shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                         'Verilator or the RISC-V compiler unavailable')
    def test_soc_harts_dispatch_functions_built_for_their_own_isa(self):
        script = ROOT / 'scripts/software_target.py'
        subprocess.run([sys.executable, script, '--soc', fixture_path('mixed_cores'), '--output', self.output],
                       check=True, capture_output=True)
        target = read_target(self.output / 'software-target.json')
        shared = set(isa.implied_extensions(isa.parse(target['compiler']['march'])))
        harts = target['harts']
        self.assertEqual([hart['hart'] for hart in harts], list(range(target['hart_count'])))
        self.assertGreater(len({hart['core'] for hart in harts}), 1)
        for hart in harts:
            self.assertLessEqual(shared, set(isa.implied_extensions(isa.parse(hart['march']))))
        multiplying = [hart['hart'] for hart in harts if 'm' in isa.implied_extensions(isa.parse(hart['march']))]
        self.assertNotIn('m', shared)
        self.assertTrue(multiplying)
        makefile = (self.output / 'compiler.mk').read_text()
        for hart in harts:
            self.assertIn(f"PRISM_HART{hart['hart']}_MARCH := {hart['march']}\n", makefile)
        number = multiplying[0]
        # Hart number's function may multiply in hardware; the others call libgcc.
        source = self.directory / 'dispatch.c'
        source.write_text(f'''#include "prism_harts.h"
#if !PRISM_HART{number}_HAS_M
#error hart {number} lacks M
#endif
__attribute__((target("arch=" PRISM_HART{number}_MARCH)))
unsigned native_product(unsigned a, unsigned b) {{ return a * b; }}
unsigned common_product(unsigned a, unsigned b) {{ return a * b; }}
unsigned product(unsigned hart, unsigned a, unsigned b) {{
    return hart == {number} ? native_product(a, b) : common_product(a, b);
}}
''')
        prefix = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-')
        objects = self.directory / 'dispatch.o'
        subprocess.run([prefix + 'gcc', f"-march={target['compiler']['march']}", f"-mabi={target['compiler']['abi']}",
                        '-O2', '-c', '-I' + str(self.output), str(source), '-o', str(objects)],
                       check=True, capture_output=True, text=True)
        listing = subprocess.run([prefix + 'objdump', '-dr', str(objects)], check=True,
                                 capture_output=True, text=True).stdout
        functions = dict(re.findall(r'<(\w+)>:\n((?:.+\n)+)', listing))
        self.assertRegex(functions['native_product'], r'\smul\s')
        self.assertNotRegex(functions['common_product'], r'\smul\s')
        self.assertIn('__mulsi3', functions['common_product'])

    def test_export_checks_runtime_requirements_against_implied_extensions(self):
        linker = self.directory / 'runtime.ld'
        linker.write_text('')
        runtime = self.directory / 'runtime.toml'
        runtime.write_text('name = "runtime_fixture"\nstack_bytes = 512\nlinker = "runtime.ld"\n'
                           'required_native_extensions = ["zmmul"]\napplication_abi = "prism_ram_app_v4"\n')
        target = export(self.map, 'rv32im', self.output, runtime=runtime)
        self.assertEqual(target['runtime']['required_native_extensions'], ['zmmul'])
        with self.assertRaisesRegex(ValueError, 'Runtime requires ISA extensions: zmmul'):
            export(self.map, 'rv32i', self.output, runtime=runtime)

    def runtime_with_files(self, sources, headers):
        runtime = self.directory / 'runtime.toml'
        (self.directory / 'app.ld').write_text('')
        runtime.write_text('name = "fixture"\nstack_bytes = 512\nlinker = "app.ld"\n'
                           'required_native_extensions = []\napplication_abi = "prism_ram_app_v4"\n'
                           f'sources = {json.dumps(sources)}\nheaders = {json.dumps(headers)}\n')
        return runtime

    def test_runtime_files_cannot_replace_generated_target_inputs(self):
        layout = SimpleNamespace(config={}, memory={'ram_bytes': 4096},
                                 core={'capabilities': {'native_extensions': ['i']}})
        for name in ('memory.ld', 'runtime.ld', 'compiler.mk', 'memory-map.json', 'software-target.json'):
            with self.subTest(name=name):
                (self.directory / name).write_text('custom runtime input')
                runtime = self.runtime_with_files([], [name])
                with self.assertRaisesRegex(ValueError, re.escape(name)):
                    export(self.map, 'rv32i', self.output, runtime=runtime)
                self.assertFalse(self.output.exists())
                with self.assertRaisesRegex(ValueError, re.escape(name)):
                    runtime_profile(layout, runtime)

    def test_runtime_exports_declared_symlink_names(self):
        source = self.directory / 'implementation.c'
        source.write_text('int helper(void) { return 1; }\n')
        (self.directory / 'public.c').symlink_to(source)
        runtime = self.runtime_with_files(['public.c'], [])
        target = export(self.map, 'rv32i', self.output, runtime=runtime)
        self.assertIn(str(self.output / 'public.c'), target['runtime']['sources'])
        self.assertEqual((self.output / 'public.c').read_bytes(), source.read_bytes())
        self.assertFalse((self.output / source.name).exists())
        (self.directory / 'compiler.mk').symlink_to(source)
        runtime = self.runtime_with_files(['compiler.mk'], [])
        with self.assertRaisesRegex(ValueError, 'compiler[.]mk'):
            export(self.map, 'rv32i', self.output, runtime=runtime)

    def test_runtime_requires_distinct_names_in_both_file_lists(self):
        (self.directory / 'private').mkdir()
        for name in ('public.h', 'private/public.h'):
            (self.directory / name).write_text('')
        for sources, headers in ((['public.h'], ['private/public.h']), ('public.h', []), ([], [123])):
            with self.subTest(sources=sources, headers=headers):
                runtime = self.runtime_with_files(sources, headers)
                with self.assertRaisesRegex(ValueError, 'Runtime'):
                    export(self.map, 'rv32i', self.output, runtime=runtime)

    def test_rejects_old_runtime_and_exported_abi(self):
        target = export(self.map, 'rv32i_zicsr', self.output)
        target['runtime']['application_abi'] = 'prism_ram_app_v3'
        descriptor = self.output / 'software-target.json'
        descriptor.write_text(json.dumps(target))
        with self.assertRaisesRegex(ValueError, 'requires prism_ram_app_v4'):
            read_target(descriptor)
        runtime = self.directory / 'runtime.toml'
        runtime.write_text('name = "old"\nstack_bytes = 2048\nlinker = "linker.ld"\n'
                           'required_native_extensions = []\napplication_abi = "prism_ram_app_v3"\n')
        with self.assertRaisesRegex(ValueError, 'must use prism_ram_app_v4'):
            export(self.map, 'rv32i_zicsr', self.output, runtime=runtime)

    def test_read_target_rejects_invalid_ram_bounds(self):
        export(self.map, 'rv32i_zicsr', self.output)
        descriptor = self.output / 'software-target.json'
        target = json.loads(descriptor.read_text())
        target['runtime']['stack_bytes'] = target['memory_map']['storage']['ram']['bytes']
        descriptor.write_text(json.dumps(target))
        with self.assertRaisesRegex(ValueError, 'RAM bounds'):
            read_target(descriptor)

    def test_hart_counts_must_agree_and_reserve_space_for_every_stack(self):
        target = export(self.map, 'rv32i_zicsr', self.output, hart_count=2)
        descriptor = self.output / 'software-target.json'
        for count in (1, True, 2.0):
            with self.subTest(count=count):
                target['memory_map']['hart_count'] = count
                descriptor.write_text(json.dumps(target))
                with self.assertRaisesRegex(ValueError, 'hart_count'):
                    read_target(descriptor)
        del target['hart_count']
        for count in (0, False, '2', target['memory_map']['storage']['ram']['bytes']):
            with self.subTest(map_only=count):
                target['memory_map']['hart_count'] = count
                descriptor.write_text(json.dumps(target))
                with self.assertRaises(ValueError):
                    read_target(descriptor)
        target['memory_map']['hart_count'] = 2
        descriptor.write_text(json.dumps(target))
        self.assertEqual(read_target(descriptor)['memory_map']['hart_count'], 2)

    def test_uploader_reserves_every_harts_stack_before_opening_serial(self):
        target = export(self.map, 'rv32i_zicsr', self.output, hart_count=2)
        descriptor = self.output / 'software-target.json'
        descriptor.write_text(json.dumps(target))
        image = self.directory / 'single-hart.elf'
        storage = target['memory_map']['storage']['ram']
        single_hart_capacity = storage['bytes'] - target['runtime']['stack_bytes']
        image.write_bytes(elf(address=storage['base'], capacity=single_hart_capacity))
        with patch('sys.argv', ['uart_upload.py', '--software-target', str(descriptor),
                               '--image', str(image), '--port', 'unused']), \
                patch('scripts.uart_upload.SerialPort') as serial, \
                patch('scripts.uart_upload.upload'), contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as result:
                uart_upload.main()
        self.assertEqual(result.exception.code, 1)
        serial.assert_not_called()


if __name__ == '__main__':
    unittest.main()
