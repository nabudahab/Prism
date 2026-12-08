"""Interrupt identities, explicit routing boundaries and runtime hook linkage.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_interrupts"""
from pathlib import Path
from tests.soc_inputs import (
    copy_configs,
    copy_sources,
    fixture_input,
    fixture_path,
)
from tests.source_gate import require_core
import shutil
import struct
import subprocess
import tempfile
import tomllib
import unittest
import os
from unittest.mock import patch

from scripts.build import layout
from scripts.build.memory import interrupt_sources
from scripts.build.registers import copy_map
from scripts.software_target import export

ROOT = Path(__file__).resolve().parents[1]


class InterruptContractTests(unittest.TestCase):
    """Validate IRQ source routing, exported constants and application hook linkage."""

    def test_source_bits_are_distinct_from_machine_causes(self):
        self.assertEqual(interrupt_sources({'interrupts': {'gpio_a': 0, 'uart': 2}}), {'gpio_a': 0, 'uart': 2})
        for source in ({'a': 0, 'b': 0}, {'a': 32}, {'a': True}, {'a': -1}, {'bad-name': 1}):
            with self.subTest(source=source), self.assertRaises(ValueError):
                interrupt_sources({'interrupts': source})

    def test_routes_and_controller_presence_are_validated_before_elaboration(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            copy_configs(root)
            for name in ('source', 'scripts', 'testbench', 'verification'):
                if name == "source":
                    copy_sources(root)
                else:
                    (root / name).symlink_to(ROOT / name, target_is_directory=True)
            config = fixture_path('scalar', root=root)
            original = config.read_text()
            cases = []
            for device, route, message in (
                    ('uart', '"absent"', 'unique declared source'),
                    ('spi', '"uart"', 'unique declared source'),
                    ('timer', '"uart"', 'machine timer'),
                    ('irq', '"uart"', 'no declared interrupt output'),
                    ('uart', 'true', 'interrupt must name a route or be false')):
                anchor = f'[peripherals.{device}]'
                self.assertEqual(original.count(anchor), 1)
                cases.append((original.replace(anchor, f'{anchor}\ninterrupt = {route}'), message))
            cases.append((original[:original.index('[peripherals.irq]')], 'needs a controller'))
            with patch.object(layout, 'ROOT', root):
                for text, message in cases:
                    config.write_text(text)
                    with self.subTest(message=message), self.assertRaisesRegex(ValueError, message):
                        layout.Layout(config)

    def test_accelerator_irq_reservations_preserve_installed_hardware(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            copy_configs(root)
            for name in ('source', 'scripts', 'testbench', 'verification'):
                if name == "source":
                    copy_sources(root)
                else:
                    (root / name).symlink_to(ROOT / name, target_is_directory=True)
            memory_map = root / fixture_input('scalar', 'memory').relative_to(ROOT)
            reserved_text = memory_map.read_text()
            unreserved_text = reserved_text
            reserved_sources = tomllib.loads(reserved_text)['interrupts']
            accelerators = {name: source for name, source in reserved_sources.items()
                            if name.startswith('accelerator_')}
            self.assertTrue(accelerators)
            for name, source in accelerators.items():
                anchor = f'{name} = {source}\n'
                self.assertEqual(unreserved_text.count(anchor), 1)
                unreserved_text = unreserved_text.replace(anchor, '')
            unreserved_sources = tomllib.loads(unreserved_text)['interrupts']
            self.assertEqual({k: v for k, v in reserved_sources.items()
                              if not k.startswith('accelerator_')}, unreserved_sources)
            with patch.object(layout, 'ROOT', root):
                for role in ('scalar', 'dma_pair', 'extended_devices', 'cacheless', 'routed_gpio', 'upstream'):
                    config = fixture_path(role, root=root)
                    with self.subTest(config=config):
                        require_core(role)
                        memory_map.write_text(unreserved_text)
                        before = layout.Layout(config, build_root=root / 'before' / role)
                        memory_map.write_text(reserved_text)
                        after = layout.Layout(config, build_root=root / 'after' / role)
                        self.assertEqual(before.peripherals, after.peripherals)
                        for filename in ('soc_peripherals.sv', 'tile_selection.vh', 'memory.ld'):
                            self.assertEqual((before.generated / filename).read_bytes(),
                                             (after.generated / filename).read_bytes())
                        assembly = (after.generated / 'soc_peripherals.sv').read_text()
                        for source in accelerators.values():
                            self.assertIn(f"assign irq_sources[{source}] = 1'b0;", assembly)
                        self.assertEqual(before.bus_masters, after.bus_masters)
                        self.assertEqual(after.config.get('num_tiles', 1), before.config.get('num_tiles', 1))

    def test_runtime_objects_and_headers_are_self_contained_exports(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            memory_path = output / 'memory.toml'
            copy_map(fixture_input('scalar', 'memory'), memory_path)
            text = memory_path.read_text()
            anchor = '[interrupts]\n'
            self.assertEqual(text.count(anchor), 1)
            memory_path.write_text(text.replace(anchor, anchor + 'top_bit = 31\n'))
            target = export(memory_path, 'rv32i_zicsr', output)
            self.assertEqual(target['runtime']['sources'][:3],
                             [str(output / name) for name in ('image.S', 'irq.c', 'prism_irq_dispatch.c')])
            self.assertEqual(target['runtime']['sources'][3:],
                             [str(output / name) for name in target['drivers'] if name.endswith('.c')])
            for name in ('image.S', 'irq.c', 'image.h', 'trap.h', 'trap_causes.h', 'prism_irq_handlers.h'):
                self.assertTrue((output / name).is_file())
            header = (output / 'prism_memory_map.h').read_text()
            memory = tomllib.loads(memory_path.read_text())
            for name, bit in memory['interrupts'].items():
                prefix = f'PRISM_IRQ_{name.upper()}'
                self.assertIn(f'{prefix}_BIT 0x{bit:08x}', header)
                self.assertIn(f'{prefix}_MASK 0x{1 << bit:08x}', header)
                self.assertIn(f'{prefix}_CLAIM_ID 0x{bit + 1:08x}', header)
                self.assertNotIn(f'{prefix}_ID ', header)
            controller = fixture_input('scalar', 'peripherals', 'irq', 'component')
            registers = tomllib.loads(controller.read_text())['registers']
            for register in registers:
                name = register['name'].upper()
                self.assertIn(f"PRISM_IRQ_{name}_OFFSET 0x{register['offset']:08x}", header)
            callbacks = (output / 'prism_irq_handlers.h').read_text()
            self.assertIn('void top_bit_irq_handler(void);', callbacks)

    def test_runtime_rejects_callback_name_collisions(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            map_path = output / 'memory.toml'
            copy_map(fixture_input('scalar', 'memory'), map_path)
            original = map_path.read_text()
            anchor = '[interrupts]\n'
            self.assertEqual(original.count(anchor), 1)
            for name in ('timer', 'software', 'external'):
                map_path.write_text(original.replace(anchor, anchor + f'{name} = 31\n'))
                with self.subTest(name=name), self.assertRaisesRegex(ValueError, f'{name}_irq_handler collides'):
                    export(map_path, 'rv32i_zicsr', output)

    @unittest.skipUnless(shutil.which('cc'), 'Host C compiler unavailable')
    def test_dispatch_uses_the_installed_device_name_and_falls_back(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            config = output / 'soc.toml'
            pwm = fixture_input('populated_pair', 'peripherals', 'pwm', 'component')
            config.write_text(f'extends = "{fixture_path("populated_pair")}"\n'
                              '[peripherals]\npwm = false\n'
                              f'[peripherals.light]\ncomponent = "{pwm}"\n'
                              'region = "pwm"\ninterrupt = "pwm"\n'
                              'connections = {pwm_out = "pwm_out", pwm_oe = "pwm_oe"}\n')
            selected = layout.Layout(config, build_root=output / 'layout')
            export(selected.memory_path, selected.software_target['compiler']['march'],
                   output, selected_layout=selected)
            callbacks = (output / 'prism_irq_handlers.h').read_text()
            self.assertIn('void light_irq_handler(void);', callbacks)
            self.assertIn('void spi_irq_handler(void);', callbacks)
            self.assertNotIn('void pwm_irq_handler(void);', callbacks)
            self.assertNotIn('void gpio_b_irq_handler(void);', callbacks)
            app = output / 'probe.c'
            app.write_text('''#include "trap.h"
#include "prism_irq_handlers.h"

void prism_dispatch_external_irq(uint32_t claim_id);
static int light_hits;
static int external_hits;

void light_irq_handler(void)
{
    ++light_hits;
}

void external_irq_handler(void)
{
    ++external_hits;
}

int main(void)
{
    prism_dispatch_external_irq(PRISM_IRQ_LIGHT_CLAIM_ID);
    if (light_hits != 1 || external_hits != 0) {
        return 1;
    }
    prism_dispatch_external_irq(PRISM_IRQ_SPI_CLAIM_ID);
    if (light_hits != 1 || external_hits != 1) {
        return 2;
    }
    prism_dispatch_external_irq(0);
    prism_dispatch_external_irq(33); // An ID outside the controller's 1..32 range.
    return light_hits != 1 || external_hits != 3;
}
''')
            executable = output / 'probe'
            subprocess.run(['cc', '-std=c11', '-O2', str(app), str(output / 'irq.c'),
                            str(output / 'prism_irq_dispatch.c'), '-o', str(executable)],
                           check=True, timeout=30)
            result = subprocess.run([str(executable)], timeout=10)
            self.assertEqual(result.returncode, 0)

    @unittest.skipUnless(shutil.which((os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc')), 'RISC-V GCC unavailable')
    def test_named_strong_application_callback_overrides_only_its_weak_default(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            target = export(fixture_input('scalar', 'memory'), 'rv32i_zicsr_zifencei', output)
            source = output / 'app.c'
            slots = ('timer_irq_handler', 'software_irq_handler', 'prism_dispatch_external_irq')
            names = ('timer_irq_handler', 'software_irq_handler', 'external_irq_handler', 'pwm_irq_handler')
            for name in names:
                with self.subTest(hook=name):
                    source.write_text('#include "trap.h"\n#include "prism_irq_handlers.h"\n'
                                      f'void {name}(void) {{}}\nint main(void) {{ return 0; }}\n')
                    subprocess.run([(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'), '-march=rv32i_zicsr_zifencei', '-mabi=ilp32',
                        '-Os', '-ffreestanding', '-nostdlib', '-nostartfiles', '-msmall-data-limit=0', '-mno-relax',
                        '-I' + str(output), '-L' + str(output), '-T' + str(output / 'linker.ld'),
                        *target['runtime']['sources'], str(source), '-o', str(output / 'app.elf')],
                        check=True, capture_output=True)
                    symbols = subprocess.check_output([(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'nm'), str(output / 'app.elf')], text=True)
                    self.assertRegex(symbols, ' T ' + name)
                    self.assertNotIn(' trap_entry', symbols)
                    self.assertNotIn(' _start', symbols)
                    binary = output / 'app.bin'
                    subprocess.run([(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'objcopy'), '-O', 'binary', str(output / 'app.elf'), str(binary)], check=True)
                    # The v4 header ends with timer, software and dispatcher addresses.
                    words = struct.unpack_from('<4s8I', binary.read_bytes())
                    self.assertEqual(words[0], b'PRM4')
                    addresses = {fields[-1]: int(fields[0], 16) for line in symbols.splitlines()
                                 if len(fields := line.split()) == 3}
                    self.assertEqual(words[6:], tuple(addresses[slot] for slot in slots))
                    # Public declarations preserve ordinary C++ definitions' C linkage.
                    result = subprocess.run([(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'g++'), '-x', 'c++', '-std=c++11',
                        '-march=rv32i_zicsr_zifencei', '-mabi=ilp32', '-I' + str(output), '-c', str(source),
                        '-o', str(output / 'cpp.o')], capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    cpp = subprocess.check_output([(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'nm'), str(output / 'cpp.o')], text=True)
                    self.assertRegex(cpp, ' T ' + name)


if __name__ == '__main__':
    unittest.main()
