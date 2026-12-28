"""Validate DMA request routing, coherent master ports and installed exports.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_dma_config
"""
from copy import deepcopy
import json
from pathlib import Path
import tempfile
import tomllib
import unittest
from unittest.mock import patch

from scripts.build.components import Components
from scripts.build.layout import Layout
from scripts.build.registers import copy_map
from scripts.software_target import export
from tests.soc_inputs import fixture_input, fixture_path, fixture_tile, soc_text

ROOT = Path(__file__).resolve().parents[1]
DMA_SOC = fixture_path('dma_pair')
FABRIC = fixture_input('coherent_pair', 'fabric')
DMA_COMPONENT = fixture_input('dma_pair', 'peripherals', 'dma', 'component')


class DmaConfigurationTests(unittest.TestCase):
    """Check installed master counts, request routing and reset constraints."""

    ONE_TILE_DMA = f'''[peripherals.dma]
component = "{DMA_COMPONENT}"
region = "dma"
connections = {{}}
'''

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='prism-dma-config-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def selected(self, overrides='', *, parent=DMA_SOC, name='soc', text=None):
        manifest = self.root / f'{name}.toml'
        manifest.write_text(text if text is not None else f'extends = {json.dumps(str(parent))}\n' + overrides)
        return Layout(manifest, build_root=self.root / name)

    def test_inherited_register_component_validates_and_exports_sdk(self):
        component = self.root / 'dma.toml'
        component.write_text(f'extends = "{DMA_COMPONENT}"\n')
        selected = self.selected(f'[peripherals.dma]\ncomponent = {json.dumps(str(component))}\n')
        output = self.root / 'sdk'
        export(selected.memory_path, selected.software_target['compiler']['march'],
               output, selected_layout=selected)
        header = (output / 'prism_memory_map.h').read_text()
        registers = tomllib.loads(DMA_COMPONENT.read_text())['registers']
        control = next(register for register in registers if register['name'] == 'channel0_control')
        self.assertIn(f"#define PRISM_DMA_CHANNEL0_CONTROL_OFFSET 0x{control['offset']:08x}", header)
        self.assertIn('#define PRISM_DMA ((prism_dma_regs_t *)', header)
        self.assertIn('.memory(masters[0])', (selected.generated / 'soc_peripherals.sv').read_text())

    def test_requests_and_master_reach_the_generated_bank(self):
        selected = self.selected()
        bank = (selected.generated / 'soc_peripherals.sv').read_text()
        self.assertEqual(selected.bus_masters, ['dma'])
        self.assertIn('mmio_if.host masters[1]', bank)
        self.assertIn('wire uart_tx_request;', bank)
        self.assertIn('wire uart_rx_request;', bank)
        self.assertIn('.tx_request(uart_tx_request)', bank)
        self.assertIn('.rx_request(uart_rx_request)', bank)
        self.assertIn('wire [31:0] dma_requests;', bank)
        for number in range(32):
            level = {1: 'ENABLE_SERIAL && uart_tx_request',
                     2: 'ENABLE_SERIAL && uart_rx_request'}.get(number, "1'b0")
            self.assertIn(f'assign dma_requests[{number}] = {level};', bank)
        self.assertIn(".REQUEST_PRESENT(32'h00000000 | (ENABLE_SERIAL ? 32'h00000006 : 32'b0))", bank)
        # On its own clock the DMA samples the request levels; otherwise it reads them directly.
        self.assertIn('.requests(dma_request_levels)', bank)
        self.assertIn('request_meta <= dma_requests;', bank)
        self.assertIn('assign dma_request_levels = dma_requests;', bank)
        self.assertIn('.memory(masters[0])', bank)
        self.assertNotIn('assign masters[0].valid', bank)
        header = (selected.generated / 'tile_selection.vh').read_text()
        self.assertIn('`define PRISM_NUM_MASTERS 1\n', header)
        self.assertIn('`define PRISM_FABRIC_MASTERS\n', header)

    def test_peripheral_request_outputs_reach_the_bank_and_header(self):
        bindings = {'spi': {'tx': 'spi_tx', 'rx': 'spi_rx'}, 'i2c': {'tx': 'i2c_tx', 'rx': 'i2c_rx'},
                    'adc': {'sample': 'adc_sample'}}
        overrides = ''.join(f'[peripherals.{device}]\ndma_requests = {{ '
                            + ', '.join(f'{output} = "{line}"' for output, line in outputs.items()) + ' }\n'
                            for device, outputs in bindings.items())
        selected = self.selected(overrides)
        numbers = tomllib.loads(selected.memory_path.read_text())['dma_requests']
        bank = (selected.generated / 'soc_peripherals.sv').read_text()
        header = (selected.generated / 'prism_memory_map.h').read_text()
        for device, outputs in bindings.items():
            for output, line in outputs.items():
                with self.subTest(line=line):
                    signal = f'{device}_{output}_request'
                    self.assertIn(f'.{output}_request({signal})', bank)
                    self.assertRegex(bank, rf'assign dma_requests\[{numbers[line]}\] = (.* && )?{signal};')
                    self.assertIn(f'#define PRISM_DMA_REQUEST_{line.upper()} 0x{numbers[line]:08x}\n', header)

    def test_watchdog_resets_masters_and_masks_their_exemption_bits(self):
        selected = self.selected(f'''[peripherals.watchdog]
component = "{fixture_input("extended_devices", "peripherals", "watchdog", "component")}"
region = "watchdog"
interrupt = "watchdog"
connections = {{ reset_request = "watchdog_reset_request" }}
''')
        dma = next(device for device in selected.peripherals if device['name'] == 'dma')
        self.assertIsNone(dma['exempt_bit'])
        bank = (selected.generated / 'soc_peripherals.sv').read_text()
        memory = tomllib.loads(selected.memory_path.read_text())
        installed = {(binding.get('region', name), binding.get('offset', 0))
                     for name, binding in selected.config['peripherals'].items() if name != 'dma'}
        mask = sum(1 << record['bit'] for record in memory['exempt'].values()
                   if (record['region'], record.get('offset', 0)) in installed)
        self.assertIn(f".EXEMPT_MASK(32'h{mask:x})", bank)
        self.assertIn("soc_reset_leaf dma_reset(.clk(dma_clk), .source_n_rst(dma_source_n_rst),\n"
                      ".board_n_rst(board_n_rst), .hold_reset(reset_active && !1'b0)", bank)
        header = (selected.generated / 'prism_memory_map.h').read_text()
        self.assertNotIn('PRISM_WATCHDOG_EXEMPT_DMA', header)

    def test_bus_master_exemption_binding_fails_soc_validation(self):
        path = self.root / 'memory.toml'
        copy_map(fixture_input('scalar', 'memory'), path)
        text = path.read_text()
        anchor = '[exempt]\n'
        self.assertEqual(text.count(anchor), 1)
        path.write_text(text.replace(anchor, anchor + 'dma = { bit = 8, region = "dma" }\n'))
        with self.assertRaisesRegex(ValueError, 'dma: exempt assignment targets an always-reset block'):
            self.selected(f'memory = {json.dumps(str(path))}\n')

    def test_peripheral_formals_must_be_valid_and_unique(self):
        variants = [
            ('[bus_master]\nport = "bus"', '', 'duplicate peripheral port'),
            ('[bus_master]\nport = "irq"', '', 'duplicate peripheral port'),
            ('[bus_master]\nport = "requests"', '', 'duplicate peripheral port'),
            ('[dma_requests.sample]\ninterface = "prism_dma_request_v1"\nport = "requests"',
             '', 'duplicate peripheral port'),
            ('[ports.irq]\ndirection = "output"\nwidth = 1', 'irq = "observe"', 'duplicate peripheral port'),
            ('base_parameter = "REQUEST_PRESENT"', '', 'duplicate peripheral parameter'),
            ('[bus_master]\nport = "module"', '', 'invalid peripheral port'),
            ('[ports.bad-pin]\ndirection = "input"\nwidth = 1', 'bad-pin = "sense"', 'invalid peripheral port'),
            ('base_parameter = "parameter"', '', 'invalid peripheral parameter'),
        ]
        for index, (declaration, pins, message) in enumerate(variants):
            with self.subTest(declaration=declaration):
                component = self.root / f'device{index}.toml'
                component.write_text(f'extends = "{DMA_COMPONENT}"\n{declaration}\n')
                record = (f'[peripherals.dma]\ncomponent = "{component}"\n'
                          f'region = "dma"\nconnections = {{{pins}}}\n')
                with self.assertRaisesRegex(ValueError, message):
                    self.selected(record, parent=fixture_path('scalar'), name=f'case{index}')

    def test_different_input_ports_can_share_one_logical_signal(self):
        component = self.root / 'inputs.toml'
        component.write_text(f'extends = "{DMA_COMPONENT}"\n[ports]\n'
                             'left = { direction = "input", width = 1 }\n'
                             'right = { direction = "input", width = 1 }\n')
        record = (f'[peripherals.dma]\ncomponent = "{component}"\nregion = "dma"\n'
                  'connections = { left = "sense", right = "sense" }\n')
        selected = self.selected(record, parent=fixture_path('scalar'))
        bank = (selected.generated / 'soc_peripherals.sv').read_text()
        self.assertIn('.left(sense)', bank)
        self.assertIn('.right(sense)', bank)

    def test_master_count_scales_with_installed_controllers(self):
        selected = self.selected('''[peripherals.dma1]
component = "''' + str(fixture_input('dma_pair', 'peripherals', 'dma', 'component')) + '''"
region = "dma"
offset = 128
interrupt = false
connections = {}
''')
        bank = (selected.generated / 'soc_peripherals.sv').read_text()
        self.assertEqual(selected.bus_masters, ['dma', 'dma1'])
        self.assertIn('mmio_if.host masters[2]', bank)
        for number in range(2):
            self.assertIn(f'.memory(masters[{number}])', bank)
        self.assertIn('`define PRISM_NUM_MASTERS 2\n', (selected.generated / 'tile_selection.vh').read_text())

    def test_zero_masters_has_one_idle_port_on_both_fabrics(self):
        for config in ('scalar', 'coherent_pair'):
            with self.subTest(config=config):
                selected = self.selected(parent=fixture_path(config), name=config)
                bank = (selected.generated / 'soc_peripherals.sv').read_text()
                self.assertIn('mmio_if.host masters[1]', bank)
                for field, value in (('clk', 'bus.clk'), ('n_rst', 'bus.n_rst'),
                                     ('valid', "1'b0"), ('write', "1'b0"),
                                     ('address', "'0"), ('write_data', "'0"), ('byte_enable', "'0")):
                    self.assertIn(f'assign masters[0].{field} = {value};', bank)
                self.assertNotIn('wire [31:0] dma_requests;', bank)
                header = (selected.generated / 'tile_selection.vh').read_text()
                self.assertIn('`define PRISM_NUM_MASTERS 0\n', header)
                self.assertIn('`define PRISM_FABRIC_MASTERS\n', header)

    def test_bound_request_requires_a_declared_output(self):
        with self.assertRaisesRegex(ValueError, "uart: component declares no DMA request output 'absent'"):
            self.selected('[peripherals.uart]\ndma_requests = { absent = "uart_tx" }\n')

    def test_bound_request_requires_a_unique_memory_map_line(self):
        for binding in ('tx = "missing"', 'rx = "uart_tx"'):
            with self.subTest(binding=binding), self.assertRaisesRegex(
                    ValueError, r'uart\.(tx|rx): DMA request needs a unique line declared in the memory map'):
                self.selected(f'[peripherals.uart]\ndma_requests = {{ {binding} }}\n')

    def test_generated_request_signals_must_be_unique(self):
        uart = fixture_input('scalar', 'peripherals', 'uart', 'component')
        renamed = self.root / 'renamed-uart.toml'
        renamed.write_text(f'extends = {json.dumps(str(uart))}\n')
        original = Components.load

        def load(components, path, active=()):
            record = original(components, path, active)
            if Path(path).resolve() == renamed:
                record = deepcopy(record)
                record['dma_requests']['bar_tx'] = record['dma_requests'].pop('tx')
            return record

        with patch.object(Components, 'load', load):
            for name in ('foo', 'other'):
                overrides = f'''[peripherals.foo_bar]
component = {json.dumps(str(uart))}
region = "uart"
offset = 128
interrupt = false
connections = {{ rx = "first_rx", tx = "first_tx" }}
dma_requests = {{ tx = "uart_tx" }}
[peripherals.{name}]
component = {json.dumps(str(renamed))}
region = "uart"
offset = 160
interrupt = false
connections = {{ rx = "second_rx", tx = "second_tx" }}
dma_requests = {{ bar_tx = "uart_rx" }}
[peripherals.dma]
component = "{fixture_input("dma_pair", "peripherals", "dma", "component")}"
region = "dma"
connections = {{}}
'''
                with self.subTest(name=name):
                    if name == 'foo':
                        with self.assertRaisesRegex(ValueError, 'DMA request signal has multiple outputs: foo_bar_tx_request'):
                            self.selected(overrides, parent=fixture_path('coherent_pair'), name=name)
                    else:
                        selected = self.selected(overrides, parent=fixture_path('coherent_pair'), name=name)
                        bank = (selected.generated / 'soc_peripherals.sv').read_text()
                        for signal in ('foo_bar_tx_request', 'other_bar_tx_request'):
                            self.assertEqual(bank.count(f'wire {signal};'), 1)

    def test_bound_request_requires_an_installed_controller(self):
        with self.assertRaisesRegex(ValueError, r'uart\.tx: DMA request needs an installed DMA controller'):
            self.selected('[peripherals]\ndma = false\n')

    def test_one_tile_fabric_connects_a_master(self):
        selected = self.selected(self.ONE_TILE_DMA, parent=fixture_path('scalar'))
        self.assertEqual(selected.bus_masters, ['dma'])
        header = (selected.generated / 'tile_selection.vh').read_text()
        self.assertNotIn('`define PRISM_TILE_ARRAY\n', header)
        self.assertIn('`define PRISM_FABRIC_MASTERS\n', header)
        self.assertIn('`define PRISM_NUM_MASTERS 1\n', header)

    def test_one_tile_master_needs_a_coherent_data_cache(self):
        original = Components.load
        data_cache = fixture_tile('scalar', 'data_cache')

        def load(components, path, active=()):
            record = original(components, path, active)
            if Path(path).resolve() == data_cache:
                record = deepcopy(record)
                record.get('interfaces', {}).pop('coherent', None)
                for table in ('microarchitecture', 'microarchitecture_options'):
                    record.get(table, {}).pop('COHERENCE_PROTOCOL', None)
            return record

        with patch.object(Components, 'load', load), self.assertRaisesRegex(
                ValueError, 'dma: a bus master on one-tile fabric .* needs a data cache that declares '
                            'interfaces.coherent'):
            self.selected(self.ONE_TILE_DMA, parent=fixture_path('scalar'))

    def test_master_needs_both_fabric_contract_keys(self):
        original = Components.load
        fabric = Components().load(FABRIC)['name']
        for table, key in (('interfaces', 'master'), ('integration', 'master_count_parameter')):
            def load(components, path, active=()):
                record = original(components, path, active)
                if Path(path).resolve() == FABRIC:
                    record = deepcopy(record)
                    del record[table][key]
                return record
            with self.subTest(key=f'{table}.{key}'), patch.object(Components, 'load', load):
                with self.assertRaisesRegex(ValueError, f'dma: fabric {fabric} has no prism_mmio64_v1 bus master port'):
                    self.selected()

    def test_array_master_ports_require_a_coherent_fabric(self):
        original = Components.load

        def load(components, path, active=()):
            record = original(components, path, active)
            if Path(path).resolve() == FABRIC:
                record = deepcopy(record)
                del record['interfaces']['coherent']
            return record

        with patch.object(Components, 'load', load), self.assertRaisesRegex(
                ValueError, 'tile-array fabric with bus master ports must declare interfaces.coherent'):
            self.selected()

    def test_one_coherent_tile_can_install_dma(self):
        selected = self.selected('num_tiles = 1\n')
        self.assertEqual(selected.config['num_tiles'], 1)
        self.assertEqual(selected.bus_masters, ['dma'])
        self.assertIn('`define PRISM_TILE_ARRAY\n', (selected.generated / 'tile_selection.vh').read_text())

    def test_installed_export_filters_unbound_request_symbols(self):
        source = soc_text(DMA_SOC)
        anchor = 'dma_requests = { tx = "uart_tx", rx = "uart_rx" }'
        self.assertEqual(source.count(anchor), 1)
        cases = (('base', None, {}), ('dma', source, {'uart_tx': 1, 'uart_rx': 2}),
                 ('tx_only', source.replace(anchor, 'dma_requests = { tx = "uart_tx" }'), {'uart_tx': 1}))
        for name, text, requests in cases:
            with self.subTest(case=name):
                selected = self.selected(parent=fixture_path('scalar'), text=text, name=name)
                output = self.root / f'{name}-sdk'
                export(selected.memory_path, selected.software_target['compiler']['march'],
                       output, selected_layout=selected)
                record = json.loads((output / 'memory-map.json').read_text())
                self.assertEqual(record['dma_requests'], requests)
                header = (output / 'prism_memory_map.h').read_text()
                for line, number in (('uart_tx', 1), ('uart_rx', 2)):
                    symbol = f'#define PRISM_DMA_REQUEST_{line.upper()} 0x{number:08x}\n'
                    self.assertEqual(symbol in header, line in requests)
                if text is not None:
                    self.assertIn('PRISM_DMA_CHANNEL1_STATUS_OFFSET 0x00000030', header)
                    self.assertIn('PRISM_DMA_IRQ_PENDING_OFFSET 0x00000044', header)


if __name__ == '__main__':
    unittest.main()
