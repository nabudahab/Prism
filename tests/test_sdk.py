"""Check config-derived SDK contents and preservation before invoking PlatformIO.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_sdk
"""
import json
import hashlib
import os
from pathlib import Path
import shutil
import tarfile
import tempfile
import tomllib
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import zipfile

from scripts.build.layout import Layout
from scripts.build.platforms import load_platform
from scripts.build.system import Clock, SoC, System
from scripts.build.system_platform import Board, ClockSource, MemoryBinding, clock_resources, domain_rates
from scripts.firmware import build
from scripts.sdk import clocks_header, create, publish, stage_project, system_clocks
from tests.soc_inputs import fixture_board, fixture_input, fixture_path, fixture_platform, soc_text

ROOT = Path(__file__).resolve().parents[1]


class ClockHeaderTests(unittest.TestCase):
    def setUp(self):
        self.clock = clock_resources(load_platform(fixture_platform())[0])
        soc = SoC('chip', str(fixture_path('scalar')), 'cpu', 'cpu')
        self.system = System((soc,), (Clock('cpu'),))

    def test_device_limit_applies_before_rounding_to_whole_hz(self):
        vco = self.clock['vco_hz']
        divider = next(n for n in range(self.clock['min_divider'], self.clock['max_divider'] + 1)
                       if vco % n and vco // n != self.clock['input_hz'])
        board = Board(fixture_board(), (ClockSource('cpu', vco / divider / 1_000_000),))
        limits = {'min_hz': 1, 'max_hz': vco // divider}
        device = {'name': 'sensor', 'data': {'peripheral_clock': limits}}
        layout = SimpleNamespace(config={}, peripherals=[device])
        with self.assertRaisesRegex(ValueError, 'chip.sensor.*peripheral clock'):
            system_clocks(self.system, board, 'chip', layout)
        limits['max_hz'] += 1
        rates = system_clocks(self.system, board, 'chip', layout)
        self.assertEqual(rates['devices']['sensor'], vco // divider)

    def test_controller_rate_must_match_the_system_and_reference(self):
        with tempfile.TemporaryDirectory() as directory:
            controller = Path(directory) / 'controller.toml'
            binding = MemoryBinding('chip', str(controller))
            reference = self.clock['input_hz']
            for input_hz, mhz in ((reference, 81), (reference + 1, 80)):
                controller.write_text(f'[memory_controller]\ninput_hz = {input_hz}\n'
                                      'user_hz = 80000000\ncapacity_bytes = 65536\n')
                board = Board(fixture_board(), (ClockSource('cpu', mhz),), memory=binding)
                with self.subTest(input_hz=input_hz, mhz=mhz), self.assertRaisesRegex(ValueError, 'clock mismatch'):
                    domain_rates(self.system, board)
            board = Board(fixture_board(), (ClockSource('cpu', 80),), memory=binding)
            controller.write_text(f'[memory_controller]\ninput_hz = {reference}\n'
                                  'user_hz = 80000000\ncapacity_bytes = 65536\n')
            self.assertEqual(domain_rates(self.system, board), {'cpu': 80000000})

    def test_generated_domains_must_fit_the_board(self):
        vco = self.clock['vco_hz']
        count = self.clock['max_generated_domains'] + 1
        dividers = [n for n in range(self.clock['min_divider'], self.clock['max_divider'] + 1)
                    if vco / n != self.clock['input_hz']][:count]
        self.assertEqual(len(dividers), count)
        clocks = (*self.system.clocks, *(Clock(f'c{i}') for i in range(count - 1)))
        board = Board(fixture_board(), tuple(ClockSource(domain.name, vco / n / 1_000_000)
                                             for domain, n in zip(clocks, dividers)))
        with self.assertRaisesRegex(ValueError, 'generated clock domains'):
            domain_rates(System(self.system.socs, clocks), board)

    def test_clock_names_must_be_distinct_after_uppercase_conversion(self):
        for devices in ({'hart0': 25000000}, {'sensor': 25000000, 'SENSOR': 50000000}):
            with self.subTest(devices=devices), self.assertRaisesRegex(ValueError, '_CLOCK_HZ'):
                clocks_header({'harts': [100000000], 'devices': devices})
        header = clocks_header({'harts': [100000000], 'devices': {'hart1': 25000000}})
        self.assertIn('#define PRISM_HART1_CLOCK_HZ 25000000u', header)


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
        self.assertEqual(target['runtime']['sources'],
                         [*(Path(source).name for source in runtime['sources']), 'prism_irq_dispatch.c'])
        for source in target['runtime']['sources']:
            self.assertTrue((directory / 'sdk/target' / source).is_file())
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

    def test_wake_register_follows_the_installed_interrupt_controller(self):
        config = self.root / 'controller.toml'
        source = soc_text(fixture_path('scalar'))
        anchor = '[peripherals.irq]'
        self.assertEqual(source.count(anchor), 1)
        config.write_text(source.replace(anchor, '[peripherals.controller]\nregion = "irq"'))
        sdk = self.stage(config) / 'sdk/target'
        header = (sdk / 'prism_memory_map.h').read_text().splitlines()
        self.assertIn('#define PRISM_RUNTIME_MSIP_SET (PRISM_CONTROLLER->msip_set)', header)
        self.assertFalse(any(line.startswith('#define PRISM_IRQ ') for line in header))

    def test_an_unrelated_bank_named_irq_does_not_offer_hart_wakes(self):
        config = self.root / 'unrelated.toml'
        source = soc_text(fixture_path('scalar'))
        for name in ('uart', 'spi', 'gpio_a'):
            anchor = f'[peripherals.{name}]'
            self.assertEqual(source.count(anchor), 1)
            source = source.replace(anchor, anchor + '\ninterrupt = false')
        start = source.index('[peripherals.irq]')
        end = source.index('[peripherals.timer]', start)
        source = source[:start] + source[end:]
        config.write_text(source.replace('[peripherals.gpio_a]', '[peripherals.irq]\nregion = "gpio_a"'))
        sdk = self.stage(config) / 'sdk/target'
        header = (sdk / 'prism_memory_map.h').read_text()
        self.assertIn('#define PRISM_IRQ ((prism_gpio_regs_t *)', header)
        self.assertNotIn('PRISM_RUNTIME_MSIP_SET', header)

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
        for name, error in (('ram', 'symbol collision'), ('runtime_msip_set', 'collide')):
            with self.subTest(device=name):
                header = f'[peripherals.{name}]\nregion = "gpio_a"\ninterrupt = "gpio_a"'
                config.write_text(source.replace(anchor, header))
                with self.assertRaisesRegex(ValueError, error):
                    self.stage(config, name=name)

    def test_device_pointer_must_allow_the_selected_clock_names(self):
        source = soc_text(fixture_path('scalar'))
        anchor = '[peripherals.gpio_a]'
        self.assertEqual(source.count(anchor), 1)
        config = self.root / 'clock.toml'
        replacement = '[peripherals.hart0_clock_hz]\nregion = "gpio_a"\ninterrupt = "gpio_a"'
        config.write_text(source.replace(anchor, replacement))
        layout = Layout(config, build_root=self.root / 'layout')
        stage_project(layout, self.root / 'soc')
        with self.assertRaisesRegex(ValueError, 'PRISM_HART0_CLOCK_HZ'):
            stage_project(layout, self.root / 'system', {'harts': [100000000], 'devices': {}})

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
