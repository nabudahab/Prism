"""Check config-derived SDK contents and preservation before invoking PlatformIO.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_sdk
"""
import json
import hashlib
import os
from pathlib import Path
import re
import shutil
import tarfile
import tempfile
import tomllib
import unittest
from unittest.mock import patch
import zipfile

from scripts.build.layout import Layout
from scripts.build.registers import drivers
from scripts.firmware import build
from scripts.sdk import create, publish, stage_project
from tests.soc_inputs import fixture_board, fixture_input, fixture_path, soc_text

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
class SDKTests(unittest.TestCase):
    """Check that SDK output carries the installed devices, interrupt names and compiler target."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='prism-sdk-test-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def stage(self, config=None, name='staged'):
        directory = self.root / name
        directory.mkdir()
        layout = Layout(config or fixture_path('scalar'), build_root=self.root / (name + '-layout'))
        stage_project(layout, directory)
        return directory

    def test_installed_devices_irqs_and_isa_form_the_sdk_contract(self):
        directory = self.stage()
        target = json.loads((directory / 'sdk/target/software-target.json').read_text())
        self.assertEqual((directory / 'sdk/target/unchecked.h').read_bytes(),
                         (ROOT / 'firmware/include/unchecked.h').read_bytes())
        selected = Layout(fixture_path('scalar'), build_root=self.root / 'layout')
        self.assertEqual(target['compiler'], selected.software_target['compiler'])
        self.assertEqual(target['cores'], [selected.core['name']] * target['hart_count'])
        self.assertTrue((directory / 'sdk/target/prism_harts.h').is_file())
        header = (directory / 'sdk/target/prism_memory_map.h').read_text()
        memory = tomllib.loads(selected.memory_path.read_text())
        names = selected.config['peripherals'].keys()
        sources = memory['interrupts'].keys() & names
        self.assertEqual(target['memory_map']['mmio']['regions'].keys(), names)
        for name in names:
            self.assertIn(f'#define PRISM_{name.upper()}_BASE ', header)
        for name in memory['mmio']['regions'].keys() - names:
            self.assertNotIn(f'#define PRISM_{name.upper()}_BASE ', header)
        for name, bit in memory['interrupts'].items():
            prefix = f'#define PRISM_IRQ_{name.upper()}'
            self.assertEqual(f'{prefix}_BIT 0x{bit:08x}' in header, name in sources)
            self.assertEqual(f'{prefix}_CLAIM_ID 0x{bit + 1:08x}' in header, name in sources)
        self.assertEqual(set(target['memory_map']['interrupts']), sources)
        loader = tomllib.loads(selected.boot_service.read_text())
        runtime = tomllib.loads((selected.boot_service.parent / loader['runtime']).read_text())
        installed = [path for path in dict.fromkeys(Path(device['path']) for device in selected.peripherals
                                                    if device['data'].get('registers'))
                     for path in drivers(path)]
        self.assertTrue(installed)
        self.assertEqual(target['runtime']['sources'],
                         [*(Path(source).name for source in runtime['sources']), 'prism_irq_dispatch.c',
                          *(path.name for path in installed if path.suffix == '.c')])
        for source in target['runtime']['sources']:
            self.assertTrue((directory / 'sdk/target' / source).is_file())
        self.assertEqual(target['drivers'], [path.name for path in installed])
        for path in installed:
            self.assertEqual((directory / 'sdk/target' / path.name).read_bytes(), path.read_bytes())
        self.assertEqual(re.findall(r'#include "([^"]+)"', (directory / 'sdk/target/prism_drivers.h').read_text()),
                         [path.name for path in installed if path.suffix == '.h'])
        callbacks = (directory / 'sdk/target/prism_irq_handlers.h').read_text()
        for name in memory['interrupts']:
            self.assertEqual(f'void {name}_irq_handler(void);' in callbacks, name in sources)
        self.assertIn('int main(void)', (directory / 'main.c').read_text())
        self.assertIn('PRISM_GPIO_A->toggle', (directory / 'main.c').read_text())
        for name in ('platformio.ini', 'Makefile', '.clangd', '.vscode/c_cpp_properties.json',
                     'sdk/platform/platform.json', 'sdk/platform/builder/main.py'):
            self.assertTrue((directory / name).is_file(), name)

    def write_system(self, peripheral=50):
        """Two SoC instances; the second runs its CPU and its DMA controller on the fast domain."""
        path = self.root / 'fixture-system.toml'
        path.write_text(f'''name = "system"
comparative = false
[clocks]
cpu = 25
peripheral = {peripheral}
fast = 100
[socs.first]
manifest = "{fixture_path('scalar')}"
clock = "cpu"
peripheral_clock = "peripheral"
[socs.second]
manifest = "{fixture_path('dma_pair')}"
clock = "fast"
peripheral_clock = "peripheral"
device_clocks = {{ dma = "fast" }}
[board]
platform = "{fixture_board()}"
''')
        return path

    def create(self, manifest, output='application', **options):
        """Run create() with a stand-in for PlatformIO and return the application directory."""
        pio = self.root / 'pio'
        pio.write_text('#!/bin/sh\nexit 0\n')
        pio.chmod(0o755)
        with patch.dict(os.environ, {'PIO': str(pio)}):
            return create(manifest, self.root / output, **options)

    def test_a_system_supplies_each_instance_clock_rates(self):
        system = self.write_system()
        for instance, cpu, dma in (('first', 25_000_000, None), ('second', 100_000_000, 100_000_000)):
            with self.subTest(instance=instance):
                application = self.create(system, instance, system=True, instance=instance)
                header = (application / 'sdk/target/prism_clocks.h').read_text()
                self.assertIn(f'#define PRISM_HART0_CLOCK_HZ {cpu}u\n', header)
                self.assertIn('#define PRISM_UART_CLOCK_HZ 50000000u\n', header)
                self.assertEqual(f'#define PRISM_DMA_CLOCK_HZ {dma}u\n' in header, dma is not None)
                target = json.loads((application / 'sdk/target/software-target.json').read_text())
                self.assertEqual(target['clocks']['harts'], [cpu] * target['hart_count'])
                self.assertEqual(target['clocks']['devices'].keys(), target['memory_map']['mmio']['regions'].keys())

    def test_clock_rates_round_down_and_must_be_realizable(self):
        # 1 GHz / 14 is 71428571.43 Hz; the boot service build uses the same floor.
        application = self.create(self.write_system(1000 / 14), system=True, instance='first')
        self.assertIn('#define PRISM_UART_CLOCK_HZ 71428571u\n',
                      (application / 'sdk/target/prism_clocks.h').read_text())
        with self.assertRaisesRegex(ValueError, 'cannot be generated exactly'):
            self.create(self.write_system(51), 'rejected', system=True, instance='first')

    def test_instance_selects_one_soc_of_a_system(self):
        system = self.write_system()
        with self.assertRaisesRegex(ValueError, 'set INSTANCE to one of first, second'):
            self.create(system, system=True)
        with self.assertRaisesRegex(ValueError, 'INSTANCE must be one of first, second'):
            self.create(system, system=True, instance='third')
        with self.assertRaisesRegex(ValueError, 'INSTANCE selects a SoC of a system manifest'):
            self.create(fixture_path('scalar'), instance='first')

    def test_a_soc_refresh_removes_the_system_clock_rates(self):
        application = self.create(self.write_system(), system=True, instance='first')
        clocks = application / 'sdk/target/prism_clocks.h'
        self.assertTrue(clocks.is_file())
        self.create(fixture_path('scalar'))
        self.assertFalse(clocks.exists())
        self.assertNotIn('clocks', json.loads((clocks.parent / 'software-target.json').read_text()))

    def test_sdk_platform_is_the_release_tarball_content_without_a_starter_bundle(self):
        from scripts import package_platformio
        with patch.object(zipfile, 'ZipFile', side_effect=AssertionError('the SDK writes no starter ZIP')):
            directory = self.stage()
        tarball, _ = package_platformio.build(self.root / 'release')
        with tarfile.open(tarball) as package:
            released = {member.name: package.extractfile(member).read() for member in package.getmembers()}
        platform = directory / 'sdk/platform'
        staged = {path.relative_to(platform).as_posix(): path.read_bytes()
                  for path in platform.rglob('*') if path.is_file()}
        self.assertEqual(staged, released)

    def test_sdk_provenance_has_portable_distinct_input_labels(self):
        memory_source = fixture_input('scalar', 'memory')
        memory_text = memory_source.read_text()
        memory_values = tomllib.loads(memory_text)
        references = {region['registers'] for region in memory_values['mmio']['regions'].values()
                      if region.get('registers')}
        for reference in references:
            anchor = json.dumps(reference)
            self.assertIn(anchor, memory_text)
            memory_text = memory_text.replace(
                anchor, json.dumps(str((memory_source.parent / reference).resolve())))
        memory = self.root / 'memory.toml'
        memory.write_text(memory_text)
        config = self.root / 'soc.toml'
        source = soc_text(fixture_path('scalar'))
        anchor = json.dumps(str(memory_source))
        self.assertEqual(source.count(anchor), 1)
        config.write_text(source.replace(anchor, json.dumps(str(memory))))
        directory = self.stage(config)
        target_path = directory / 'sdk/target/software-target.json'
        target = json.loads(target_path.read_text())
        inputs = target['inputs']
        self.assertTrue(all(not Path(name).is_absolute() for name in inputs))
        self.assertNotIn(str(ROOT), target_path.read_text())
        self.assertNotIn(str(self.root), target_path.read_text())
        self.assertIn(hashlib.sha256(memory.read_bytes()).hexdigest(), inputs.values())
        self.assertTrue(any(name.startswith('external/') for name in inputs))
        relocated = self.root / 'relocated'
        shutil.copytree(directory, relocated)
        from scripts.software_target import read_target
        self.assertEqual(read_target(relocated / 'sdk/target/software-target.json'), target)

    def test_shared_region_exports_device_bases_and_irq_names(self):
        config = self.root / 'shared.toml'
        config.write_text(soc_text(fixture_path('scalar')) + f'''
[peripherals.second_gpio]
component = "{fixture_input("scalar", "peripherals", "gpio_a", "component")}"
region = "gpio_a"
offset = 64
interrupt = "gpio_b"
connections = {{ gpio_in = "second_in", gpio_out = "second_out", gpio_oe = "second_oe" }}
''')
        directory = self.stage(config)
        header = (directory / 'sdk/target/prism_memory_map.h').read_text()
        self.assertIn('#define PRISM_GPIO_A_BASE 0x40010000', header)
        self.assertIn('#define PRISM_SECOND_GPIO_BASE 0x40010040', header)
        self.assertIn('#define PRISM_IRQ_SECOND_GPIO_BIT 0x00000001', header)
        self.assertIn('#define PRISM_IRQ_SECOND_GPIO_CLAIM_ID 0x00000002', header)
        self.assertNotIn('#define PRISM_IRQ_GPIO_B_CLAIM_ID ', header)
        self.assertIn('PRISM_GPIO_A->toggle', (directory / 'main.c').read_text())

    @unittest.skipUnless(shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                         'RISC-V GCC unavailable')
    def test_direct_application_uses_installed_header_for_relocated_device(self):
        config = self.root / 'relocated.toml'
        text = soc_text(fixture_path('scalar'))
        anchor = '[peripherals.gpio_a]'
        self.assertEqual(text.count(anchor), 1)
        config.write_text(text.replace(
            anchor, '[peripherals.panel]\nregion = "gpio_a"\noffset = 64\ninterrupt = "gpio_a"'))
        project = self.stage(config)
        header = (project / 'sdk/target/prism_memory_map.h').read_text()
        self.assertIn('#define PRISM_PANEL_BASE 0x40010040', header)
        self.assertNotIn('#define PRISM_GPIO_A_BASE ', header)
        self.assertIn('PRISM_PANEL->toggle', (project / 'main.c').read_text())
        layout = Layout(config, build_root=self.root / 'direct-layout')
        source = self.root / 'app.c'
        source.write_text('#include "prism_memory_map.h"\n'
                          '_Static_assert(PRISM_PANEL_BASE == 0x40010040, "panel base");\n'
                          'int main(void) { return PRISM_PANEL->input; }\n')
        output = self.root / 'compiled'
        build('app', output, source, selected_layout=layout)
        self.assertEqual((output / 'runtime/prism_memory_map.h').read_text(), header)

    def test_instance_names_cannot_overwrite_memory_symbols(self):
        config = self.root / 'collision.toml'
        source = soc_text(fixture_path('scalar'))
        anchor = '[peripherals.gpio_a]'
        self.assertEqual(source.count(anchor), 1)
        config.write_text(source.replace(anchor, '[peripherals.ram]\nregion = "gpio_a"\ninterrupt = "gpio_a"'))
        with self.assertRaisesRegex(ValueError, 'symbol collision'):
            self.stage(config)

    def test_reexport_preserves_application_sources_and_rejects_edited_managed_files(self):
        staged = self.stage()
        output = self.root / 'application'
        publish(staged, output)
        main = output / 'main.c'
        main.write_text('int main(void) { return 23; }\n')
        extra = output / 'extra.c'
        extra.write_text('int extra(void) { return 7; }\n')
        publish(staged, output)
        self.assertIn('return 23', main.read_text())
        self.assertTrue(extra.is_file())
        ini = output / 'platformio.ini'
        ini.write_text(ini.read_text() + '\n; user settings\n')
        target = output / 'sdk/target/prism_memory_map.h'
        before = target.read_bytes()
        (staged / 'sdk/target/prism_memory_map.h').write_text('changed SDK\n')
        with self.assertRaisesRegex(ValueError, 'platformio.ini'):
            publish(staged, output)
        self.assertEqual(target.read_bytes(), before)
        self.assertIn('user settings', ini.read_text())

    def test_reexport_removes_bindings_for_a_disabled_device(self):
        staged = self.stage()
        output = self.root / 'application'
        publish(staged, output)
        config = self.root / 'without-gpio.toml'
        text = soc_text(fixture_path('scalar'))
        first = text.index('[peripherals.gpio_a]')
        following = text.index('[peripherals.irq]', first)
        self.assertIn('gpio_in', text[first:following])
        config.write_text(text[:first] + text[following:])
        replacement = self.stage(config, name='replacement')
        main = (output / 'main.c').read_bytes()
        publish(replacement, output)
        header = (output / 'sdk/target/prism_memory_map.h').read_text()
        self.assertNotIn('#define PRISM_GPIO_A_BASE ', header)
        self.assertNotIn('#define PRISM_IRQ_GPIO_A_CLAIM_ID ', header)
        self.assertEqual((output / 'main.c').read_bytes(), main)

    def test_reexport_rejects_symlinked_sdk_directories(self):
        staged = self.stage()
        output = self.root / 'application'
        output.mkdir()
        external = self.root / 'external'
        external.mkdir()
        (output / 'sdk').symlink_to(external, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, 'ordinary directories'):
            publish(staged, output)
        self.assertEqual(list(external.iterdir()), [])

    def test_setup_rejects_symlinked_generated_files_before_publishing(self):
        external = self.root / 'outside-application.txt'
        external.write_text('preserve this file\n')
        for relative in ('sdk/setup.log', 'compile_commands.json'):
            with self.subTest(relative=relative):
                output = self.root / Path(relative).stem
                destination = output / relative
                destination.parent.mkdir(parents=True)
                destination.symlink_to(external)
                with (patch('scripts.sdk.shutil.which', return_value='/tools/pio'),
                      patch('scripts.sdk.Layout') as layout,
                      patch('scripts.sdk.subprocess.run') as run):
                    with self.assertRaisesRegex(ValueError, 'SDK setup output requires a regular file'):
                        create(fixture_path('scalar'), output)
                    layout.assert_not_called()
                    run.assert_not_called()
                self.assertTrue(destination.is_symlink())
                self.assertEqual(external.read_text(), 'preserve this file\n')


if __name__ == '__main__':
    unittest.main()
