"""Check installed-device fixture bindings and configuration-independent records.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_bench_bindings
"""
from pathlib import Path
import tempfile
import os
import shutil
import subprocess
import tomllib
from types import SimpleNamespace
from unittest.mock import patch
import unittest

from scripts import sim_app
from scripts.build.bench_bindings import roles
from scripts.build.bench_cases import applicable, load_cases
from scripts.build.layout import Layout
from scripts.build.objects import bench
from scripts.build.software import boot_service
from scripts.build.system_tests import uart_ports
from scripts.build.test_inventory import soc_case_warnings
from tests import ci_plan
from tests.soc_inputs import _toml, fixture_input, fixture_path, soc_text

ROOT = Path(__file__).resolve().parents[1]


class BenchBindingTests(unittest.TestCase):
    """Check that bench roles follow installed devices, pin names and address bindings."""

    def setUp(self):
        (ROOT / 'local').mkdir(exist_ok=True)
        directory = tempfile.TemporaryDirectory(dir=ROOT / 'local')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def test_renamed_pins_and_noncanonical_reservation_use_installed_bindings(self):
        text = soc_text(fixture_path('scalar'))
        anchor = '[peripherals.gpio_a]'
        self.assertEqual(text.count(anchor), 1)
        text = text.replace(anchor, anchor + '\nregion = "accelerator_0"\noffset = 64\ninterrupt = "accelerator_0"')
        for pin in ('gpio_in', 'gpio_out', 'gpio_oe'):
            text = text.replace('"' + pin + '"', '"pads_' + pin + '"')
        manifest = self.root / 'soc.toml'
        manifest.write_text(text)
        layout = Layout(manifest, build_root=self.root / 'layout')
        bound = roles(layout)
        gpio = bound['gpio_a']
        self.assertEqual(gpio['base'], 0x40100040)
        facts = (layout.generated / 'soc_bench_bindings.vh').read_text()
        self.assertIn("`define BENCH_GPIO_A_BASE 32'h40100040", facts)
        self.assertIn("`define BENCH_IRQ_GPIO_A_BIT 32'd16", facts)
        self.assertIn("`define BENCH_IRQ_GPIO_A_CLAIM_ID 32'd17", facts)
        header = (layout.generated / 'soc_bench_bindings.h').read_text().splitlines()
        self.assertIn('#define BENCH_GPIO_A_ADDRESS 0x40100040u', header)
        self.assertIn('#define BENCH_IRQ_GPIO_A_BIT 16', header)
        self.assertIn('#define BENCH_IRQ_GPIO_A_MASK 0x00010000u', header)
        connections = (layout.generated / 'soc_bench_connections.vh').read_text()
        self.assertIn('.pads_gpio_out(`PRISM_CONNECT_gpio_out)', connections)
        for table_name, name in (('system_tb', 'peripheral_gpio_single'), ('soc_peripherals_tb', 'peripheral_irq')):
            table = bench(ROOT / f'testbench/soc/{table_name}.toml', layout)
            case = next(case for case in table.cases if case['name'] == name)
            self.assertTrue(applicable(case, layout), name)
        self.assertFalse(applicable({'when': {'devices': ['gpio_b']}}, layout))
        self.assertIn('`define BENCH_HAS_IRQ_GPIO_B 0', facts)
        self.assertIn("`define BENCH_IRQ_GPIO_B_CLAIM_ID 32'd0", facts)
        self.assertIn('`define BENCH_DMA_MASTER_INDEX 0', facts)

    def test_shared_input_uses_one_active_driver_or_its_idle_level(self):
        manifest = self.root / 'shared.toml'
        manifest.write_text(f'''extends = "{fixture_path('extended_devices')}"
[peripherals.uart.connections]
rx = "sample_line"
[peripherals.i2c.connections]
sda_in = "sample_line"
''')
        layout = Layout(manifest, build_root=self.root / 'layout')
        probe = self.root / 'connections.sv'
        probe.write_text('`include "soc_bench_connections.vh"\n')
        for drivers, expected in (((), "1'd1"), (('uart_rx',), 'uart_rx'), (('i2c_sda_in',), 'i2c_sda_in'),
                                  (('uart_rx', 'i2c_sda_in'), 'uart_rx')):
            with self.subTest(drivers=drivers):
                flags = [f'-DPRISM_CONNECT_{name}={name}' for name in drivers]
                text = subprocess.check_output([os.environ.get('VERILATOR', 'verilator'), '-E', '-P',
                                                f'-I{layout.generated}', *flags, str(probe)], text=True)
                self.assertEqual(text.count('.sample_line('), 1)
                self.assertIn(f'.sample_line({expected})', text)

    def test_only_cases_that_drive_independent_inputs_need_separate_ports(self):
        for shared in (True, False):
            with self.subTest(shared=shared):
                manifest = self.root / 'pads.toml'
                manifest.write_text(f'''extends = "{fixture_path('extended_devices')}"
[peripherals.gpio_a.connections]
gpio_in = "pad_a"
[peripherals.gpio_b.connections]
gpio_in = "{'pad_a' if shared else 'pad_b'}"
[peripherals.i2c.connections]
scl_in = "clock_wire"
sda_in = "{'clock_wire' if shared else 'data_wire'}"
''')
                layout = Layout(manifest, build_root=self.root / str(shared))
                for top, names in (('system_tb', ('peripheral_gpio_single', 'peripheral_gpio',
                                                  'interrupt_schedule_lat2_seed1', 'peripheral_i2c')),
                                   ('soc_peripherals_tb', ('gpio_routes', 'peripheral_irq'))):
                    table = bench(ROOT / f'testbench/soc/{top}.toml', layout)
                    cases = {case['name']: case for case in table.cases}
                    for name in names:
                        needs_separate = name in ('peripheral_gpio', 'interrupt_schedule_lat2_seed1', 'peripheral_i2c')
                        with self.subTest(case=name):
                            self.assertEqual(applicable(cases[name], layout), not (shared and needs_separate))

    def test_distinct_input_list_names_two_or_more_different_input_signals(self):
        layout = Layout(fixture_path('scalar'), build_root=self.root / 'layout')
        table = bench(ROOT / 'testbench/soc/system_tb.toml', layout)
        for pins in ([], ['uart_rx'], ['uart_rx', 'uart_rx'], [1, 'uart_rx']):
            with self.subTest(pins=pins), self.assertRaisesRegex(ValueError, 'distinct_inputs'):
                load_cases([{'name': 'bad', 'when': {'distinct_inputs': pins}}], table)
        for pin in ('uart_tx', 'no_driver'):
            self.assertFalse(applicable({'when': {'distinct_inputs': ['uart_rx', pin]}}, layout))

    def test_system_bench_elaborates_when_only_the_console_has_pins(self):
        parent = Layout(fixture_path('coherent_pair'), build_root=self.root / 'parent')
        removed = [device['name'] for device in parent.peripherals
                   if device['connections'] and device['name'] != 'uart']
        self.assertGreater(len(removed), 1)
        manifest = self.root / 'soc.toml'
        manifest.write_text(f'extends = "{fixture_path("coherent_pair")}"\n[peripherals]\n' +
                            ''.join(f'{name} = false\n' for name in removed))
        layout = Layout(manifest, build_root=self.root / 'layout')
        self.assertEqual({name for name in layout.assembly['peripheral_ports']}, {'uart_rx', 'uart_tx'})
        sources = [source for source in layout.files if source.suffix in ('.sv', '.v')]
        result = subprocess.run([os.environ.get('VERILATOR', 'verilator'), '--lint-only', '--timing', '-Wno-fatal',
                                 *layout.verilator_flags(), f'-I{ROOT / "testbench/soc"}', '--top-module', 'system_tb',
                                 *map(str, sources), str(ROOT / 'testbench/soc/system_tb.sv')],
                                cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, '\n'.join(line for line in result.stderr.splitlines() if '%Error' in line))

    def test_inherited_component_roles_bind_masters_and_cover_custom_instances(self):
        parent = self.root / 'parent.toml'
        component = fixture_input('extended_devices', 'peripherals', 'dma', 'component')
        parent.write_text(f'''extends = "{component}"
[[bench_roles]]
name = "unwired"
pins = {{ missing_port = "fixture_signal" }}
[[bench_roles]]
name = "accelerator_0"
pins = {{}}
[[bench_roles]]
name = "fallback"
pins = {{}}
''')
        child = self.root / 'child.toml'
        child.write_text('extends = "parent.toml"\n')
        manifest = self.root / 'soc.toml'
        manifest.write_text(f'''extends = "{fixture_path('extended_devices')}"
[peripherals.lower]
component = "child.toml"
region = "dma"
offset = 128
interrupt = false
connections = {{}}
[peripherals.higher]
component = "child.toml"
region = "accelerator_0"
interrupt = false
connections = {{}}
''')
        case = {'covers': ['accelerator_0', 'cover_only'],
                'when': {'devices': ['accelerator_0']}}
        description = SimpleNamespace(cases=[case, {'when': {
            'devices': ['unwired'], 'device_interrupts': ['interrupt_only'], 'exempt': ['exempt_only']}}])
        with patch('scripts.build.bench_cases.integration_benches', return_value=[description]):
            layout = Layout(manifest, build_root=self.root / 'layout')
            warnings = soc_case_warnings(layout)
        bound = roles(layout)
        self.assertNotIn('unwired', bound)
        self.assertEqual(bound['accelerator_0']['name'], 'higher')
        self.assertEqual(bound['fallback']['name'], 'lower')
        self.assertEqual(ci_plan.implementations(layout, 'accelerator_0'), {str(child)})
        self.assertEqual(ci_plan.implementations(layout, 'cover_only'), set())
        self.assertNotIn('WARN no applicable SoC case declares coverage of higher', warnings)
        self.assertIn('WARN no applicable SoC case declares coverage of lower', warnings)
        facts = (layout.generated / 'soc_bench_bindings.vh').read_text()
        self.assertIn('`define BENCH_ACCELERATOR_0_MASTER_INDEX 2\n', facts)
        self.assertIn('`define BENCH_FALLBACK_MASTER_INDEX 1\n', facts)
        for role in ('UNWIRED', 'COVER_ONLY', 'INTERRUPT_ONLY', 'EXEMPT_ONLY'):
            self.assertIn(f'`define BENCH_HAS_{role} 0\n', facts)

    @unittest.skipUnless(shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                         'RISC-V GCC unavailable')
    def test_application_inputs_follow_the_installed_devices(self):
        from scripts.build.bench_cases import prepare
        from scripts.firmware import build

        text = soc_text(fixture_path('extended_devices'))
        route = 'dma_requests = { tx = "uart_tx", rx = "uart_rx" }'
        self.assertEqual(text.count(route), 1)
        text = text.replace(route, 'dma_requests = { tx = "spi_tx", rx = "spi_rx" }')
        for role, name in (('uart', 'console'), ('gpio_a', 'panel'), ('spi', 'serial'),
                           ('dma', 'copier'), ('irq', 'controller'), ('timer', 'ticks')):
            anchor = f'[peripherals.{role}]'
            self.assertEqual(text.count(anchor), 1)
            header = f'[peripherals.{name}]\nregion = "{role}"'
            if role not in ('irq', 'timer'):
                header += f'\ninterrupt = "{role}"'
            text = text.replace(anchor, header)
        manifest = self.root / 'renamed.toml'
        manifest.write_text(text)
        layout = Layout(manifest, build_root=self.root / 'layout')
        table = bench(ROOT / 'testbench/soc/system_tb.toml', layout)
        cases = {case['name']: case for case in table.cases}
        for name in ('application_interrupts', 'application_wfi', 'boot_hart', 'code_visibility',
                     'coherent_parallel', 'dma_application', 'dma_workload_ram1_async0',
                     'uart_loader_25', 'watchdog_restart'):
            with self.subTest(case=name):
                self.assertTrue(applicable(cases[name], layout))
                output = self.root / name
                with patch('scripts.firmware.build', wraps=build) as compiler:
                    prepare(table, cases[name], layout, output)
                if name == 'dma_application':
                    line = layout.memory['dma_requests']['spi_tx']
                    self.assertIn(f'BENCH_UART_TX_REQUEST={line}', compiler.call_args.kwargs['defines'])
                for program in cases[name]['programs']:
                    self.assertTrue((output / 'inputs' / program['name'] / 'program.elf').is_file())

    @unittest.skipUnless(shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                         'RISC-V GCC unavailable')
    def test_dma_input_compiles_with_the_installed_bank_and_interrupt_identity(self):
        manifest = self.root / 'soc.toml'
        component = fixture_input('extended_devices', 'peripherals', 'dma', 'component')
        manifest.write_text('extends = "' + str(fixture_path('extended_devices')) + '"\n'
                            '[peripherals]\ndma = false\n'
                            f'[peripherals.copy_engine]\ncomponent = "{component}"\nconnections = {{}}\n'
                            'region = "accelerator_0"\ninterrupt = "accelerator_0"\n')
        layout = Layout(manifest, build_root=self.root / 'layout')
        table = bench(ROOT / 'testbench/soc/system_tb.toml', layout)
        case = next(case for case in table.cases if case['name'] == 'dma_workload_ram1_async0')
        self.assertTrue(applicable(case, layout))
        from scripts.build.bench_cases import prepare
        from scripts.firmware import build
        with patch('scripts.firmware.build', wraps=build) as compiler:
            prepare(table, case, layout, self.root / 'inputs')
        self.assertEqual(compiler.call_args.kwargs['defines'], [
            'BENCH_DMA_BASE=1074790400', 'BENCH_DMA_IRQ_MASK=65536',
            'BENCH_DMA_IRQ_HANDLER=copy_engine_irq_handler', 'BENCH_UART_TX_REQUEST=1', 'BENCH_UART_RX_REQUEST=2'])
        self.assertTrue((self.root / 'inputs/inputs/app/program.elf').is_file())

    def test_interrupt_programs_require_their_own_routed_devices(self):
        source = soc_text(fixture_path('extended_devices'))
        for name, route in (('gpio_a', 'false'), ('gpio_b', '"gpio_a"')):
            anchor = f'[peripherals.{name}]'
            self.assertEqual(source.count(anchor), 1)
            source = source.replace(anchor, anchor + f'\ninterrupt = {route}')
        manifest = self.root / 'routed.toml'
        manifest.write_text(source)
        layout = Layout(manifest, build_root=self.root / 'layout')
        table = bench(ROOT / 'testbench/soc/system_tb.toml', layout)
        case = next(case for case in table.cases if case['name'] == 'application_interrupts')
        self.assertFalse(applicable(case, layout))
        anchor = '[peripherals.gpio_a]\ninterrupt = false'
        self.assertEqual(source.count(anchor), 1)
        source = source.replace(anchor, '[peripherals.gpio_a]\ninterrupt = "gpio_b"')
        anchor = '[peripherals.spi]'
        self.assertEqual(source.count(anchor), 1)
        manifest.write_text(source.replace(anchor, anchor + '\ninterrupt = "accelerator_0"'))
        connected = Layout(manifest, build_root=self.root / 'connected')
        self.assertTrue(applicable(case, connected))

    def test_timer_application_requires_a_connected_timer(self):
        manifest = self.root / 'disconnected.toml'
        manifest.write_text(f'extends = "{fixture_path("scalar")}"\n[peripherals.timer]\ninterrupt = false\n')
        layout = Layout(manifest, build_root=self.root / 'layout')
        table = bench(ROOT / 'testbench/soc/system_tb.toml', layout)
        case = next(case for case in table.cases if case['name'] == 'application_wfi')
        self.assertFalse(applicable(case, layout))
        metadata = (layout.generated / 'soc_peripheral_layout.vh').read_text()
        self.assertIn('PERIPHERAL_TIMER_INDEX = -1;', metadata)

    def test_application_and_system_benches_use_the_boot_services_serial_port(self):
        path = fixture_input('scalar', 'boot_service')
        service = tomllib.loads(path.read_text())
        for key in ('startup', 'source', 'linker', 'runtime'):
            service[key] = str(path.parent / service[key])
        for key in ('sources', 'headers'):
            service[key] = [str(path.parent / name) for name in service[key]]
        service['uart']['region'] = 'sysctrl'
        alternate = self.root / 'service.toml'
        alternate.write_text(''.join(f'{key} = {_toml(value)}\n' for key, value in service.items()))
        manifest = self.root / 'serial.toml'
        manifest.write_text(f'''extends = "{fixture_path('scalar')}"
boot_service = "service.toml"
[peripherals.upload]
component = "{fixture_input('scalar', 'peripherals', 'uart', 'component')}"
region = "sysctrl"
interrupt = false
connections = {{ rx = "upload_rx", tx = "upload_tx" }}
''')
        layout = Layout(manifest, build_root=self.root / 'layout')
        selected = boot_service(layout)
        self.assertEqual(selected['logical_ports'], {'rx': 'upload_rx', 'tx': 'upload_tx'})
        self.assertEqual(roles(layout)['uart']['base'], selected['uart_base'])
        self.assertEqual(uart_ports(layout), ('upload_rx', 'upload_tx'))
        header = (layout.generated / 'soc_bench_bindings.h').read_text()
        self.assertIn('#define BENCH_UART_REGS PRISM_UPLOAD\n', header)
        self.assertIn(f"#define BENCH_UART_ADDRESS 0x{selected['uart_base']:08x}u\n", header)
        connections = (layout.generated / 'soc_bench_connections.vh').read_text()
        self.assertIn('.upload_tx(`PRISM_CONNECT_uart_tx)', connections)
        self.assertNotIn('.uart_tx(`PRISM_CONNECT_uart_tx)', connections)

    def test_application_loopbacks_and_cases_follow_renamed_logical_ports(self):
        source = soc_text(fixture_path('extended_devices'))
        for pin in ('uart_rx', 'uart_tx', 'gpio_in', 'gpio_out', 'gpio_oe', 'spi_miso', 'spi_mosi'):
            anchor = f'= "{pin}"'
            self.assertIn(anchor, source)
            source = source.replace(anchor, f'= "pad_{pin}"', 1)
        manifest = self.root / 'pins.toml'
        manifest.write_text(source)
        layout = Layout(manifest, build_root=self.root / 'layout')
        table = bench(ROOT / 'testbench/soc/system_tb.toml', layout)
        cases = {case['name']: case for case in table.cases}
        for name in ('application_interrupts', 'application_wfi', 'boot_hart', 'code_visibility',
                     'uart_loader_25', 'dma_application'):
            with self.subTest(case=name):
                self.assertTrue(applicable(cases[name], layout))
        self.assertFalse(applicable({'when': {'ports': ['uart_tx']}}, layout))
        sim_app.prepare_instance(layout, self.root, loopbacks=sim_app.application_loopbacks(layout))
        bindings = (self.root / 'app_soc_instance.vh').read_text()
        self.assertIn('.pad_gpio_in(pin_pad_gpio_out & pin_pad_gpio_oe)', bindings)
        self.assertIn('.pad_spi_miso(pin_pad_spi_mosi)', bindings)
        self.assertIn('assign application_gpio_out = pin_pad_gpio_out;', bindings.splitlines())
        self.assertIn('.pad_uart_tx(uart_tx)', bindings)

    def test_timer_bench_programs_the_timer_that_drives_the_interrupt(self):
        parent = fixture_input('scalar', 'peripherals', 'timer', 'component')
        child = self.root / 'alternate.toml'
        child.write_text(f'extends = "{parent}"\n')
        for component in (parent, child):
            with self.subTest(component=component):
                manifest = self.root / 'timers.toml'
                manifest.write_text(f'''extends = "{fixture_path('scalar')}"
[peripherals.timer]
interrupt = false
[peripherals.wakeup]
component = "{component}"
region = "sysctrl"
connections = {{}}
''')
                layout = Layout(manifest, build_root=self.root / component.stem)
                timer = roles(layout)['timer']
                self.assertEqual(timer['name'], 'wakeup')
                header = (layout.generated / 'soc_bench_bindings.h').read_text()
                self.assertIn('#define BENCH_TIMER_REGS PRISM_WAKEUP\n', header)
                facts = (layout.generated / 'soc_bench_bindings.vh').read_text()
                self.assertIn(f"`define BENCH_TIMER_BASE 32'h{timer['base']:08x}\n", facts)
                metadata = (layout.generated / 'soc_peripheral_layout.vh').read_text()
                self.assertIn(f'PERIPHERAL_TIMER_INDEX = {layout.peripherals.index(timer)};', metadata)

    def test_controller_placement_only_constrains_cases_requesting_the_service_address(self):
        manifest = self.root / 'moved.toml'
        manifest.write_text(f'extends = "{fixture_path("extended_devices")}"\n[peripherals.irq]\nregion = "sysctrl"\n')
        layout = Layout(manifest, build_root=self.root / 'layout')
        self.assertFalse(applicable({'when': {'service_irq': True}}, layout))
        self.assertTrue(applicable({'when': {'service_irq': False}}, layout))
        table = bench(ROOT / 'testbench/soc/system_tb.toml', layout)
        for name in ('coherent_parallel', 'peripheral_dma', 'watchdog_restart', 'dma_workload_ram1_async0'):
            case = next(case for case in table.cases if case['name'] == name)
            self.assertTrue(applicable(case, layout), name)

    def test_memory_endpoint_cases_check_the_installed_capacity(self):
        layout = Layout(fixture_path('scalar'), build_root=self.root / 'layout')
        table = bench(ROOT / 'testbench/soc/system_tb.toml', layout)
        for name in ('boot', 'fpga'):
            case = next(case for case in table.cases if case['name'] == name)
            self.assertTrue(applicable(case, layout))
            capacity = layout.memory['ram_bytes']
            layout.memory['ram_bytes'] = case['when']['min_ram_bytes'] - 1
            self.assertFalse(applicable(case, layout))
            layout.memory['ram_bytes'] = capacity
        fault = next(case for case in table.cases if case['name'] == 'store_queue_fault')
        layout.cache_components['data'][2]['capabilities']['allocates_lines'] = False
        layout.memory['ram_bytes'] = fault['when']['max_ram_bytes'] + 1
        self.assertFalse(applicable(fault, layout))

    def test_uart_workload_requires_both_routed_requests(self):
        with tempfile.TemporaryDirectory() as directory:
            selected = Layout(fixture_path('dma_pair'), build_root=Path(directory))
            description = bench(ROOT / 'testbench/soc/system_tb.toml', selected)
            case = next(case for case in description.cases if case['name'].startswith('dma_workload_'))
            self.assertTrue(applicable(case, selected))
            path = fixture_input('dma_pair', 'peripherals', 'uart', 'component')
            uart = next(device for device in selected.peripherals if device['path'] == path)
            uart['dma_requests'].pop('rx')
            self.assertFalse(applicable(case, selected))
            register_case = next(case for case in description.cases if case['name'] == 'peripheral_dma')
            self.assertTrue(applicable(register_case, selected))
            with self.assertRaisesRegex(ValueError, 'dma_requests'):
                load_cases([{'name': 'bad', 'when': {'dma_requests': [1]}}], description)

    def test_paced_dma_requires_the_selected_serial_ports_request_outputs(self):
        manifest = self.root / 'requests.toml'
        manifest.write_text(f'''extends = "{fixture_path('dma_pair')}"
[peripherals]
watchdog = false
[peripherals.uart]
dma_requests = {{ tx = "spi_tx", rx = "spi_rx" }}
[peripherals.monitor]
component = "{fixture_input('dma_pair', 'peripherals', 'uart', 'component')}"
region = "sysctrl"
connections = {{ rx = "monitor_rx", tx = "monitor_tx" }}
interrupt = false
dma_requests = {{ tx = "uart_tx", rx = "uart_rx" }}
''')
        layout = Layout(manifest, build_root=self.root / 'layout')
        table = bench(ROOT / 'testbench/soc/system_tb.toml', layout)
        cases = {case['name']: case for case in table.cases}
        requests = roles(layout)['uart']['dma_requests']
        monitor = next(d for d in layout.peripherals if d['name'] == 'monitor')
        backup = monitor['dma_requests']
        monitor['dma_requests'] = {}
        for name in ('dma_application', 'dma_workload_ram1_async0'):
            self.assertTrue(applicable(cases[name], layout), name)
        monitor['dma_requests'] = backup
        requests.pop('rx')
        self.assertTrue(applicable(cases['dma_application'], layout))
        self.assertFalse(applicable(cases['dma_workload_ram1_async0'], layout))
        requests.pop('tx')
        self.assertFalse(applicable(cases['dma_application'], layout))
        self.assertTrue(applicable({'when': {'dma_requests': ['uart_tx', 'uart_rx']}}, layout))


if __name__ == '__main__':
    unittest.main()
