"""Reject invalid SoC bindings before elaboration, using real manifests.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_soc_composition"""
from pathlib import Path
from tests.soc_inputs import copy_configs, fixture_input, fixture_path, soc_config
import json
import os
import re
import tomllib
import xml.etree.ElementTree as ET
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from scripts.build import layout, manifests
from scripts.build.software import boot_service
from tests.soc_inputs import _toml

ROOT = Path(__file__).resolve().parents[1]


class SocCompositionTests(unittest.TestCase):
    """Validate selected storage, peripheral extents, ports and software ABI bindings."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        copy_configs(self.root)
        shutil.copytree(fixture_input('scalar', 'assembly').parent, self.root / fixture_input('scalar', 'assembly').parent.relative_to(ROOT))
        for name in ('contracts', 'core_tiles', 'memory_primitives', 'memory_fabrics', 'platform', 'caches'):
            (self.root / 'source' / name).symlink_to(ROOT / 'source' / name, target_is_directory=True)
        for name in ('verification', 'testbench', 'scripts'):
            (self.root / name).symlink_to(ROOT / name, target_is_directory=True)
        self.config = fixture_path('cacheless', root=self.root)
        self.original = self.config.read_text()
        root_patch = patch.object(layout, 'ROOT', self.root)
        root_patch.start()
        self.addCleanup(root_patch.stop)

    def replace(self, path, old, new):
        target = self.root / path
        text = target.read_text()
        self.assertIn(old, text, 'Fixture replacement no longer matches the manifest')
        target.write_text(text.replace(old, new))

    def select(self, text=None):
        if text is not None:
            self.config.write_text(text)
        return layout.Layout(soc_config('cacheless', root=layout.ROOT))

    def test_installed_device_ranges_and_port_contracts(self):
        path = soc_config('extended_devices', root=self.root)
        selected = layout.Layout(path)
        config, _ = manifests.load_inherited(path, manifests.SOC, manifests.SOC_PATHS, ('peripherals',))
        memory = tomllib.loads(Path(config['memory']).read_text())
        self.assertEqual(list(config['peripherals']), [device['name'] for device in selected.peripherals])
        self.assertEqual(set(selected.soc_components), set(config['components']))
        for device in selected.peripherals:
            manifest = tomllib.loads(device['path'].read_text())
            binding = config['peripherals'][device['name']]
            region = binding.get('region', device['name'])
            base = memory['mmio']['regions'][region]['base'] + binding.get('offset', 0)
            self.assertEqual((device['base'], device['bytes']), (base, manifest['register_bytes']))
            for pin, name in device['connections'].items():
                expected = manifest['ports'][pin]
                with self.subTest(port=name):
                    port = selected.assembly['peripheral_ports'][name]
                    self.assertEqual(port['direction'], expected['direction'])
                    self.assertEqual(port['width'], expected['width'])
                    self.assertEqual(port['idle'], expected.get('idle', 0))
                    self.assertEqual(port.get('asynchronous_input', False),
                                     expected.get('asynchronous_input', False))

    def test_service_can_select_a_distinct_uart_contract_region_and_ports(self):
        data = tomllib.loads(self.original)
        name, device = next((name, item) for name, item in data['peripherals'].items()
                            if item['connections'].keys() == {'rx', 'tx'})
        uart_path = (self.config.parent / device['component']).resolve()
        uart = tomllib.loads(uart_path.read_text())
        region = 'loader_console'
        memory_path = (self.config.parent / data['memory']).resolve()
        memory = tomllib.loads(memory_path.read_text())
        source_region = memory['mmio']['regions'][device.get('region', name)]
        destination = next(item for item in memory['mmio']['regions'].values() if 'registers' not in item and
                           item.get('status') == 'WIP')
        memory['mmio']['regions'][region] = destination.copy()
        del memory['mmio']['regions'][next(name for name, item in memory['mmio']['regions'].items()
                                          if item is destination)]
        old_source = uart_path.parent / uart['files'][0]
        replacement = uart_path.parent / 'fixture_serial.sv'
        rtl = old_source.read_text()
        for before, after in (('rx', 'from_wire'), ('tx', 'to_wire')):
            rtl, count = re.subn(r'\b' + before + r'\b', after, rtl)
            self.assertGreater(count, 0)
            uart['ports'][after] = uart['ports'].pop(before)
            device['connections'][after] = device['connections'].pop(before)
        replacement.write_text(rtl)
        for entry in uart['entrypoints'].values():
            entry['files'] = [str(replacement)]
        uart['files'] = [str(replacement)]
        uart['interfaces']['software'] = 'fixture_loader_registers'
        variant = uart_path.parent / 'fixture_uart.toml'
        variant.write_text(''.join(f'{key} = {_toml(value)}\n' for key, value in uart.items()))
        device.update(component=str(variant), region=region)
        service_path = (self.config.parent / data['boot_service']).resolve()
        service = tomllib.loads(service_path.read_text())
        for key in ('startup', 'source', 'linker', 'runtime'):
            service[key] = str((service_path.parent / service[key]).resolve())
        for key in ('sources', 'headers'):
            service[key] = [str((service_path.parent / path).resolve()) for path in service[key]]
        service['required_interfaces']['uart_registers'] = uart['interfaces']['software']
        service['uart'].update(region=region, rx='from_wire', tx='to_wire')
        modified = self.root / 'fixture-service.toml'
        modified.write_text(''.join(f'{key} = {_toml(value)}\n' for key, value in service.items()))
        data['boot_service'] = str(modified)
        memory_path.write_text(''.join(f'{key} = {_toml(value)}\n' for key, value in memory.items()))
        selected = self.select(''.join(f'{key} = {_toml(value)}\n' for key, value in data.items()))
        self.assertNotEqual(source_region['base'], destination['base'])
        self.assertEqual(boot_service(selected)['uart_base'], destination['base'])
        self.assertEqual(boot_service(selected)['logical_ports'],
                         {'rx': device['connections']['from_wire'], 'tx': device['connections']['to_wire']})
        self.assertEqual(selected.assembly['interfaces']['uart_registers'], uart['interfaces']['software'])
        header = (selected.generated / 'soc_bench_bindings.h').read_text()
        self.assertIn(f"#define BENCH_BOOT_UART_BASE 0x{destination['base']:08x}u", header)
        if shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'):
            from scripts.firmware import build
            from scripts.gate_level import DEFAULT_PROGRAMS
            from verification.program_io import prepare_program

            outcome = build('loader', self.root / 'loader', clock_hz=25_000_000,
                            peripheral_hz=50_000_000, selected_layout=selected)
            self.assertIn(f"-DPRISM_BOOT_UART_BASE=0x{destination['base']:08x}", outcome['command'])
            build('app', self.root / 'upload', ROOT / 'verification/uart_loader_app.c', selected_layout=selected)
            build('app', self.root / 'restart', ROOT / 'testbench/system/restart.c', selected_layout=selected)
            prepare_program(DEFAULT_PROGRAMS['soc'], self.root / 'gate', layout=selected)

    def test_analysis_clock_respects_every_device_limit(self):
        self.assertEqual(self.select(self.original).peripheral_hz, 100_000_000)
        component = self.root / fixture_input('extended_devices', 'peripherals', 'watchdog', 'component').relative_to(ROOT)
        component.write_text(component.read_text() + '\n[peripheral_clock]\nmin_hz = 1000000\nmax_hz = 40000000\n')
        self.assertEqual(self.select(self.watchdog()).peripheral_hz, 40_000_000)

    def watchdog(self):
        return self.original + f'''
[peripherals.supervisor]
component = "{self.root / fixture_input("extended_devices", "peripherals", "watchdog", "component").relative_to(ROOT)}"
region = "watchdog"
interrupt = false
connections = {{ reset_request = "supervisor_request" }}
'''

    def test_reset_contract_wires_board_domain_and_renamed_request(self):
        selected = self.select(self.watchdog())
        self.assertEqual(selected.reset_sources, ['supervisor_request'])
        generated = (selected.generated / 'soc_peripherals.sv').read_text()
        self.assertIn('assign soc_reset_request = supervisor_request;', generated)
        self.assertIn('.board_n_rst(board_n_rst)', generated)
        self.assertIn('`define PRISM_HAS_RESET_SOURCE 1',
                      (selected.generated / 'tile_selection.vh').read_text())
        self.assertIn('PRISM_WATCHDOG_RESET_CAUSE_WATCHDOG_MASK',
                      (selected.generated / 'prism_memory_map.h').read_text())

    def test_reset_source_contract_rejects_wrong_interface_and_pin_roles(self):
        path = self.root / fixture_input('extended_devices', 'peripherals', 'watchdog', 'component').relative_to(ROOT)
        original = path.read_text()
        for old, new in (('prism_soc_reset_v2', 'other_reset_v1'),
                         ('request_port = "reset_request"', 'request_port = "missing"'),
                         ('board_reset_port = "board_n_rst"', 'board_reset_port = "reset_request"'),
                         ('board_reset_port = "board_n_rst"', 'board_reset_port = "bus"'),
                         ('acknowledge_port = "reset_acknowledge"', 'acknowledge_port = "bus"'),
                         ('acknowledge_port = "reset_acknowledge"', 'acknowledge_port = "irq"'),
                         ('exempt_port = "exempt"', 'exempt_port = "reset_acknowledge"'),
                         ('exempt_words_parameter = "EXEMPT_WORDS"', 'exempt_words_parameter = "EXEMPT_MASK"')):
            with self.subTest(replacement=new):
                self.assertIn(old, original)
                path.write_text(original.replace(old, new))
                with self.assertRaisesRegex(ValueError, 'invalid SoC reset-source contract'):
                    self.select(self.watchdog())
        path.write_text(original)

    def test_absent_reset_source_ties_aggregate_low(self):
        selected = self.select()
        self.assertEqual(selected.reset_sources, [])
        self.assertIn("assign soc_reset_request = 1'b0;",
                      (selected.generated / 'soc_peripherals.sv').read_text())

    def test_component_roles_must_be_complete_and_known(self):
        ram_path = tomllib.loads(self.original)['components']['ram']
        for text in (self.original.replace(f'ram = {json.dumps(ram_path)}\n', ''),
                     self.original.replace('[components]', f'[components]\nextra = {json.dumps(ram_path)}')):
            with self.subTest(config=text), self.assertRaisesRegex(ValueError, 'SoC components must select exactly|unknown key.*components.extra'):
                self.select(text)

    def test_two_gpio_banks_share_sources_and_keep_independent_bindings(self):
        selected = layout.Layout(soc_config('extended_devices', root=layout.ROOT))
        gpios = [d for d in selected.peripherals if d['data']['name'] == 'gpio']
        self.assertEqual([(d['name'], d['base']) for d in gpios],
                         [('gpio_a', 0x40010000), ('gpio_b', 0x40011000)])
        self.assertEqual(gpios[0]['connections']['gpio_in'], 'gpio_in')
        self.assertEqual(gpios[1]['connections'],
                         {pin: pin.replace('gpio_', 'gpio_b_')
                          for pin in ('gpio_in', 'gpio_out', 'gpio_oe')})
        sources = selected.synthesis_sources('soc')
        self.assertEqual(sum(p.name == 'gpio.sv' for p in sources), 1)
        target = json.loads((selected.generated / 'software-target.json').read_text())
        self.assertEqual([(d['name'], d['base']) for d in target['peripherals']
                          if d['component'] == 'gpio'],
                         [('gpio_a', 0x40010000), ('gpio_b', 0x40011000)])
        header = (selected.generated / 'prism_memory_map.h').read_text()
        self.assertIn('#define PRISM_GPIO_A_BASE 0x40010000', header)
        self.assertIn('#define PRISM_GPIO_B_BASE 0x40011000', header)
        metadata = (selected.generated / 'soc_peripheral_layout.vh').read_text()
        self.assertIn("PERIPHERAL_IRQ_PRESENT = 32'h000001ff", metadata)
        self.assertIn("PERIPHERAL_GATED_IRQ_PRESENT = 32'h000001f3", metadata)

    def test_incompatible_storage_interface(self):
        self.replace(fixture_input("scalar", "components", "ram").relative_to(ROOT), 'prism_ram64_debug_v3', 'prism_ram64_debug_v2')
        with self.assertRaisesRegex(ValueError, 'ram: incompatible component interface'):
            self.select()

    def test_incompatible_peripheral_bus_interface(self):
        self.replace(fixture_input("scalar", "peripherals", "uart", "component").relative_to(ROOT), 'prism_mmio64_v1', 'another_mmio_v1')
        with self.assertRaisesRegex(ValueError, 'uart: incompatible peripheral bus interface'):
            self.select()

    def test_region_register_contract_must_match_installed_component(self):
        self.replace(fixture_input("scalar", "memory").relative_to(ROOT),
                     'peripherals/uart/component.toml', 'peripherals/spi/component.toml')
        with self.assertRaisesRegex(ValueError,
                'uart: region uart register description uses prism_spi_registers_v1.*prism_uart_registers_v1'):
            self.select()

    def test_equivalent_software_contract_in_another_manifest_is_allowed(self):
        self.assertIn('peripherals/uart/component.toml', self.original)
        original = self.root / fixture_input('scalar', 'peripherals', 'uart', 'component').relative_to(ROOT)
        alternate = original.with_name('alternate_uart.toml')
        alternate.write_text(original.read_text().replace('name = "uart"', 'name = "alternate_uart"'))
        selected = self.select(self.original.replace('peripherals/uart/component.toml', 'peripherals/uart/alternate_uart.toml'))
        self.assertEqual(selected.peripherals[0]['data']['name'], 'alternate_uart')

    def test_missing_and_extra_connections_are_rejected(self):
        for ports in ('rx = "uart_rx"', 'rx = "uart_rx", tx = "uart_tx", extra = "spi_sck"'):
            with self.subTest(ports=ports), self.assertRaisesRegex(ValueError, 'connect every declared peripheral port exactly once'):
                self.select(self.original.replace('rx = "uart_rx", tx = "uart_tx"', ports))

    def test_connection_creates_and_removes_logical_port(self):
        selected = self.select(self.original.replace('rx = "uart_rx"', 'rx = "console_receive"'))
        self.assertIn('console_receive', selected.assembly['peripheral_ports'])
        self.assertNotIn('uart_rx', selected.assembly['peripheral_ports'])
        self.assertIn('input tri1 console_receive,', (selected.generated / 'soc_ports.vh').read_text())
        self.assertIn('.console_receive(console_receive)', (selected.generated / 'soc_connections.vh').read_text())

    def test_reserved_and_invalid_port_names_are_rejected(self):
        self.assertIn('rx = "uart_rx"', self.original)
        for name in ('clk', 'dbg_data_out', 'test_port', 'halted', 'tile_clk', 'tile_n_rst', 'hart_n_rst',
                     'restart_response_selected', 'a-b', ''):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'invalid or reserved SoC logical port'):
                self.select(self.original.replace('rx = "uart_rx"', f'rx = "{name}"'))

    def test_wrong_logical_port_direction_is_rejected(self):
        with self.assertRaisesRegex(ValueError, 'uart.tx: incompatible SoC logical port uart_tx'):
            self.select(self.original.replace('rx = "uart_rx"', 'rx = "uart_tx"'))

    def test_wrong_logical_port_width_is_rejected(self):
        with self.assertRaisesRegex(ValueError, 'spi.qspi_dq_in: incompatible SoC logical port uart_rx'):
            self.select(self.original.replace('qspi_dq_in = "qspi_dq_in"', 'qspi_dq_in = "uart_rx"'))

    def test_multiple_output_drivers_are_rejected(self):
        with self.assertRaisesRegex(ValueError, 'uart_tx: multiple peripheral drivers'):
            self.select(self.original.replace('mosi = "spi_mosi"', 'mosi = "uart_tx"'))

    def test_input_broadcast_is_allowed(self):
        self.replace(fixture_input("scalar", "peripherals", "spi", "component").relative_to(ROOT), '[ports.miso]\ndirection = "input"\nwidth = 1\nidle = 0',
                     '[ports.miso]\ndirection = "input"\nwidth = 1\nidle = 1\nasynchronous_input = true')
        selected = self.select(self.original.replace('miso = "spi_miso"', 'miso = "uart_rx"'))
        self.assertEqual(selected.peripherals[1]['connections']['miso'], 'uart_rx')

    def test_overlapping_peripheral_register_ranges_are_rejected(self):
        anchor = '[peripherals.spi]'
        self.assertEqual(self.original.count(anchor), 1)
        with self.assertRaisesRegex(ValueError, 'spi: overlapping peripheral register ranges'):
            self.select(self.original.replace(anchor, anchor + '\nregion = "uart"'))

    def test_alignment_is_enforced(self):
        anchor = '[peripherals.uart]'
        self.assertEqual(self.original.count(anchor), 1)
        with self.assertRaisesRegex(ValueError, 'uart: address does not satisfy component alignment'):
            self.select(self.original.replace(anchor, anchor + '\noffset = 1'))

    def test_unknown_map_reservation_is_rejected(self):
        anchor = '[peripherals.uart]'
        self.assertEqual(self.original.count(anchor), 1)
        with self.assertRaisesRegex(ValueError, 'uart:.*(?:region|reservation).*absent'):
            self.select(self.original.replace(anchor, anchor + '\nregion = "absent"'))

    def test_alignment_requires_positive_integer(self):
        manifest = self.root / fixture_input('scalar', 'peripherals', 'uart', 'component').relative_to(ROOT)
        original = manifest.read_text()
        for alignment in ('0', '-16', '16.0', '"16"', 'true'):
            with self.subTest(alignment=alignment):
                manifest.write_text(original.replace('address_alignment = 32',
                                                     f'address_alignment = {alignment}'))
                with self.assertRaisesRegex(ValueError, 'uart:.*address_alignment.*positive integer'):
                    self.select()

    def test_replacement_extent_is_checked_with_separate_region_description(self):
        self.assertIn('peripherals/uart/component.toml', self.original)
        original = self.root / fixture_input('scalar', 'peripherals', 'uart', 'component').relative_to(ROOT)
        alternate = original.with_name('alternate_uart.toml')
        alternate.write_text(original.read_text().replace('register_bytes = 24', 'register_bytes = 20'))
        with self.assertRaisesRegex(ValueError, 'register layout extent 24 exceeds component register_bytes 20'):
            self.select(self.original.replace('peripherals/uart/component.toml', 'peripherals/uart/alternate_uart.toml'))

    def test_register_bytes_requires_positive_integer(self):
        manifest = self.root / fixture_input('scalar', 'peripherals', 'uart', 'component').relative_to(ROOT)
        original = manifest.read_text()
        for size in ('0', '-16', '16.0', '"16"', 'true'):
            with self.subTest(register_bytes=size):
                manifest.write_text(original.replace('register_bytes = 24', f'register_bytes = {size}'))
                with self.assertRaisesRegex(ValueError, 'register_bytes.*positive integer'):
                    self.select()

    def test_register_range_must_fit_reservation(self):
        anchor = '[peripherals.uart]'
        self.assertEqual(self.original.count(anchor), 1)
        for offset in ('-16', '65536', '65528', 'true'):
            with self.subTest(offset=offset), self.assertRaisesRegex(ValueError, 'uart: register range is outside its map reservation'):
                self.select(self.original.replace(anchor, f'{anchor}\noffset = {offset}'))

    def test_removed_compatibility_keys_are_rejected(self):
        for text, key in ((self.original.replace('[peripherals.uart]', '[peripherals.uart]\nlegacy_gate = "serial"'),
                           'peripherals.uart.legacy_gate'),
                          ('synthesis = "anything.toml"\n' + self.original, 'synthesis')):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, f'unknown key.*{key}'):
                self.select(text)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_added_peripheral_elaborates_without_assembly_or_wrapper_edits(self):
        selected = self.select(self.original + f'''
[peripherals.status]
component = "../{fixture_input("scalar", "peripherals", "gpio_a", "component").relative_to(ROOT)}"
region = "gpio_a"
interrupt = false
connections = {{ gpio_in = "buttons", gpio_out = "lamps", gpio_oe = "lamp_enable" }}
''')
        self.assertEqual(selected.assembly['peripheral_ports']['lamps']['width'], 8)
        result = subprocess.run(['verilator', '--lint-only', '--timing', '-Wno-fatal',
                                 *selected.verilator_flags(), '--top-module', 'synthesis_top',
                                 *map(str, selected.synthesis_sources())], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_no_peripherals_removes_all_pin_ports(self):
        selected = self.select(self.original.split('[peripherals.uart]')[0])
        self.assertEqual(selected.assembly['peripheral_ports'], {})
        self.assertEqual((selected.generated / 'soc_ports.vh').read_text(), '')
        result = subprocess.run(['verilator', '--lint-only', '--timing', '-Wno-fatal',
                                 *selected.verilator_flags(), '--top-module', 'synthesis_top',
                                 *map(str, selected.synthesis_sources())], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_replacement_components_are_elaborated_cells(self):
        configured = self.original
        replacements = []
        for role in ('ram', 'system_bus', 'peripheral_bus'):
            manifest = fixture_input('cacheless', 'components', role, root=self.root)
            record = tomllib.loads(manifest.read_text())
            kind, entry = next(iter(record['entrypoints'].items()))
            top = entry['top']
            name = 'chosen_' + role
            files = []
            anchors = 0
            for filename in entry['files']:
                source = manifest.parent / filename
                destination = self.root / (role + '_' + source.name)
                text = source.read_text()
                anchors += text.count('module ' + top)
                destination.write_text(text.replace('module ' + top, 'module ' + name))
                files.append(str(destination))
            self.assertEqual(anchors, 1, (manifest, top))
            replacement = self.root / (role + '.toml')
            dependencies = [str(manifest.parent / item) for item in record.get('dependencies', [])]
            description = ('name = ' + json.dumps(name) + '\nfiles = ' + json.dumps(files)
                           + '\ndependencies = ' + json.dumps(dependencies) + '\n')
            description += '\n[interfaces]\n' + ''.join(
                key + ' = ' + json.dumps(value) + '\n'
                for key, value in record['interfaces'].items())
            description += ('\n[entrypoints.' + kind + ']\ntop = ' + json.dumps(name)
                            + '\nfiles = ' + json.dumps(files) + '\n')
            replacement.write_text(description)
            anchor = '../' + str(manifest.relative_to(self.root))
            self.assertEqual(configured.count(anchor), 1)
            configured = configured.replace(anchor, str(replacement))
            replacements.append(name)

        def cells(text):
            selected = self.select(text)
            xml = self.root / 'design.xml'
            result = subprocess.run([
                'verilator', '--xml-only', '--timing', '-Wno-fatal',
                *selected.verilator_flags(), '--top-module', 'synthesis_top',
                '--xml-output', str(xml), *map(str, selected.synthesis_sources())],
                capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            return [node.attrib.get('submodname', '') for node in ET.parse(xml).iter('cell')]

        self.assertEqual(configured.count('[peripherals.uart]'), 1)
        empty = configured.split('[peripherals.uart]')[0]
        selected_cells = cells(empty)
        for name in replacements:
            self.assertTrue(any(cell.startswith(name) for cell in selected_cells), name)
        self.assertFalse(any(re.fullmatch(r'(uart|spi)(__.*)?', cell) for cell in selected_cells))

        manifest = self.root / fixture_input('scalar', 'peripherals', 'uart', 'component').relative_to(ROOT)
        uart = tomllib.loads(manifest.read_text())
        entry = uart['entrypoints']['peripheral']
        source = self.root / 'chosen_uart.sv'
        anchor = f'module {entry["top"]} '
        texts = [(manifest.parent / filename).read_text() for filename in entry['files']]
        original = '\n'.join(texts)
        self.assertEqual(original.count(anchor), 1)
        source.write_text(original.replace(anchor, 'module chosen_uart '))
        replacement = self.root / 'uart.toml'
        description = ('name = "chosen_uart"\nregister_bytes = ' + str(uart['register_bytes'])
                       + '\naddress_alignment = ' + str(uart['address_alignment'])
                       + '\nfiles = ' + json.dumps([str(source)])
                       + '\n[interfaces]\nmmio = "prism_mmio64_v1"\nsoftware = "prism_uart_registers_v1"'
                       + '\n[entrypoints.peripheral]\ntop = "chosen_uart"\nfiles = '
                       + json.dumps([str(source)]))
        for name, port in uart['ports'].items():
            description += '\n[ports.' + name + ']\n' + ''.join(
                key + ' = ' + json.dumps(value) + '\n' for key, value in port.items())
        description += '\n[interrupt]\n' + ''.join(
            key + ' = ' + json.dumps(value) + '\n' for key, value in uart['interrupt'].items())
        replacement.write_text(description)
        configured, removed = re.subn(r'(?ms)^\[peripherals\.spi\]\n.*?(?=^\[|\Z)', '', configured)
        self.assertEqual(removed, 1)
        anchor = '../' + fixture_input("scalar", "peripherals", "uart", "component").relative_to(ROOT).as_posix()
        self.assertEqual(configured.count(anchor), 1)
        selected_cells = cells(configured.replace(anchor, str(replacement)))
        self.assertTrue(any(cell.startswith('chosen_uart') for cell in selected_cells))
        self.assertFalse(any(re.fullmatch(r'spi(__.*)?', cell) for cell in selected_cells))

    def test_gpio_can_be_selected_without_serial_devices(self):
        text = self.original.split('[peripherals.uart]')[0] + f'''[peripherals.gpio_a]
component = "../{fixture_input("scalar", "peripherals", "gpio_a", "component").relative_to(ROOT)}"
interrupt = false
connections = {{ gpio_in = "gpio_in", gpio_out = "gpio_out", gpio_oe = "gpio_oe" }}
'''
        selected = self.select(text)
        exported = json.loads((selected.generated / 'software-target.json').read_text())
        config = tomllib.loads(text)
        binding = config['peripherals']['gpio_a']
        gpio_path = (self.config.parent / binding['component']).resolve()
        gpio = tomllib.loads(gpio_path.read_text())
        memory_path = (self.config.parent / config['memory']).resolve()
        memory = tomllib.loads(memory_path.read_text())
        address = memory['mmio']['regions']['gpio_a']['base']
        self.assertIsNone(selected.peripherals[0]['irq_bit'])
        assembly = (selected.generated / 'soc_peripherals.sv').read_text()
        self.assertIn('.irq()', assembly)
        self.assertIn("assign machine_external_irq = 1'b0;", assembly)
        self.assertEqual(exported['peripherals'], [
            {'name': 'gpio_a', 'component': gpio['name'], 'base': address, 'bytes': gpio['register_bytes']}])
        self.assertNotIn('uart_registers', selected.assembly['interfaces'])
        sources = set(selected.synthesis_sources('soc'))
        self.assertTrue({(gpio_path.parent / path).resolve()
                         for path in gpio['entrypoints']['peripheral']['files']} <= sources)
        for device in ('uart', 'spi'):
            path = fixture_input('cacheless', 'peripherals', device, 'component')
            record = tomllib.loads(path.read_text())
            self.assertFalse(sources.intersection((path.parent / name).resolve()
                                                  for name in record['entrypoints']['peripheral']['files']))


if __name__ == '__main__':
    unittest.main()
