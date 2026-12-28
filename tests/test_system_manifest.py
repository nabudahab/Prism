"""Load system TOML into the System and Board records and reject invalid compositions.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_system_manifest"""
import json
from pathlib import Path
import tempfile
import unittest

from tests.soc_inputs import fixture_board, fixture_path
from scripts.build.system import Clock, IO, Route, SoC, System, load_system, merge_clocks
from scripts.build.system_platform import Board, ClockSource, MemoryBinding

ROOT = Path(__file__).resolve().parents[1]
BASE = fixture_path('scalar')
PARENT = 'fixture-system.toml'
HEADER = ('name = "lab"\n[clocks]\ncpu = 25\nperipheral = 100\n'
          f'[socs.mcu]\nmanifest = {json.dumps(str(BASE))}\nclock = "cpu"\nperipheral_clock = "peripheral"\n')


class SystemManifestTests(unittest.TestCase):
    """Exercise route validation, generated names and inherited system bindings."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-system-manifest-')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def load(self, text, name=PARENT):
        path = self.root / name
        path.write_text(text)
        return load_system(path)

    def test_distinct_endpoints_cannot_generate_the_same_signal_name(self):
        text = 'name = "lab"\n[clocks]\nperipheral = 100\n'
        for instance, port in (('u', 'x_y'), ('u_x', 'y')):
            (self.root / f'{instance}.toml').write_text(
                f'extends = {json.dumps(str(BASE))}\nboot_service = false\n'
                f'[peripherals.gpio_a.connections]\ngpio_out = "{port}"\n')
            text += (f'[socs.{instance}]\nmanifest = "{instance}.toml"\n'
                     'clock = "peripheral"\nperipheral_clock = "peripheral"\n')
        text += (f'[board]\nplatform = "{fixture_board()}"\n[board.pins]\n'
                 'leds = { output = "u.x_y" }\nja = { output = "u_x.y" }\n')
        with self.assertRaisesRegex(ValueError, r'system\.toml: board\.pins\.ja\.output: '
                                    r'endpoints u\.x_y and u_x\.y both generate logical signal u_x_y'):
            self.load(text)

    def test_repeated_endpoint_shares_one_route_across_pins(self):
        text = (HEADER + f'[board]\nplatform = "{fixture_board()}"\n[board.pins]\n'
                'leds = { output = "mcu.gpio_out" }\nja = { output = "mcu.gpio_out" }\n')
        _, system, board, _ = self.load(text)
        self.assertEqual(system.routes, (Route('mcu_gpio_out', 'mcu', 'gpio_out'),))
        self.assertEqual({pin.resource: pin.output for pin in board.pins},
                         {'leds': 'mcu_gpio_out', 'ja': 'mcu_gpio_out'})

    def test_nets_bridges_slices_and_extends(self):
        text = (HEADER + f'[socs.second]\nmanifest = {json.dumps(str(BASE))}\nclock = "cpu"\n'
                'peripheral_clock = "peripheral"\n'
                '[nets.switches]\ndirection = "input"\nwidth = 8\nto = ["mcu.gpio_in", "second.gpio_in"]\n'
                'sample_clock = "peripheral"\n'
                '[nets.lights]\ndirection = "output"\nwidth = 8\nfrom = "second.gpio_out"\n'
                '[uart_bridges.serial]\ncomponent = "bridge.toml"\ntargets = ["mcu", "second"]\n'
                f'[board]\nplatform = "{fixture_board()}"\n[board.pins]\n'
                'uart_rx = { input = "serial.rx" }\nuart_tx = { output = "serial.tx" }\n'
                'switches = { input = "switches" }\nleds = { output = "lights" }\n'
                'ja = { output = "mcu.gpio_out", bit = 4, source_bit = 0, width = 1 }\n')
        _, system, board, _ = self.load(text)
        io = {item.name: item for item in system.io}
        self.assertEqual(io['switches'], IO('switches', 'input', 8, 'peripheral'))
        self.assertEqual(io['lights'], IO('lights', 'output', 8, 'peripheral'))
        self.assertEqual(io['serial_tx'].clock, 'peripheral')
        self.assertEqual({route.soc for route in system.routes if route.resource == 'switches'}, {'mcu', 'second'})
        self.assertEqual(system.uart_bridges[0].component, str(self.root / "bridge.toml"))
        self.assertEqual(system.uart_bridges[0].targets, ('mcu', 'second'))
        ja = next(pin for pin in board.pins if pin.resource == 'ja')
        self.assertEqual((ja.output, ja.bit, ja.width), ('mcu_gpio_out', 4, 1))
        child = self.load(f'extends = "{PARENT}"\nname = "child"\n[clocks]\ncpu = 20\n'
                          '[socs]\nsecond = false\n[uart_bridges]\nserial = false\n[nets]\nswitches = false\n'
                          'lights = false\n[board.pins]\nswitches = false\nleds = false\n'
                          'uart_rx = { input = "mcu.uart_rx" }\nuart_tx = { output = "mcu.uart_tx" }\n',
                          'child.toml')
        _, system, board, files = child
        self.assertEqual([soc.name for soc in system.socs], ['mcu'])
        self.assertEqual(dict((source.domain, source.mhz) for source in board.clocks)['cpu'], 20)
        self.assertEqual(len(files), 2)

    def test_spi_timing_records_merge_and_remove_by_controller(self):
        parent = (HEADER + f'[board]\nplatform = "{fixture_board()}"\n'
                  '[board.spi."mcu.spi"]\nmin_divider = 2\ninput_delay_ns = 5\n')
        self.load(parent)
        _, _, board, _ = self.load(f'extends = "{PARENT}"\nname = "child"\n'
                                  '[board.spi."mcu.spi"]\nmin_divider = 4\n', 'child.toml')
        self.assertEqual((board.spi[0].min_divider, board.spi[0].input_delay_ns), (4, 5))
        _, _, board, _ = self.load(f'extends = "{PARENT}"\nname = "removed"\n'
                                  '[board.spi]\n"mcu.spi" = false\n', 'removed.toml')
        self.assertEqual(board.spi, ())

    def test_invalid_systems_fail_with_the_file_and_key(self):
        board = f'[board]\nplatform = "{fixture_board()}"\n[board.pins]\n'
        cases = ((HEADER + board + 'uart_rx = { input = "other.uart_rx" }\n', 'naming a SoC in \\[socs\\]'),
                 (HEADER + board + '[board.memory]\nsoc = "missing"\ncontroller = "memory.toml"\n',
                  'board.memory.soc'),
                 (HEADER + board + 'uart_rx = { output = "mcu.uart_rx" }\nuart_tx = { input = "mcu.uart_rx" }\n',
                  'mcu.uart_rx is an output'),
                 (HEADER + '[nets.x]\ndirection = "sideways"\n' + board, 'must be "input" or "output"'),
                 (HEADER + '[nets.x]\ndirection = "input"\nfrom = "mcu.uart_tx"\n' + board, 'lists its receivers'),
                 (HEADER + '[nets.x]\ndirection = "output"\nto = ["mcu.uart_rx"]\n' + board, 'names one driver'),
                 (HEADER + '[nets.mcu_uart_rx]\ndirection = "input"\nto = ["mcu.gpio_in"]\n' + board +
                  'uart_rx = { input = "mcu.uart_rx" }\n', 'declared twice'),
                 (HEADER + '[uart_bridges.serial]\ntargets = ["mcu"]\nclock = "peripheral"\n' + board,
                  "unknown key 'uart_bridges.serial.clock'"),
                 (HEADER + '[uart_bridges.mcu]\ncomponent = "bridge.toml"\ntargets = ["mcu"]\n' + board, 'bridge and SoC instance names'),
                 (HEADER + '[uart_bridges.serial]\ntargets = ["mcu"]\n' + board,
                  'uart_bridges.serial.component must be a nonempty string'),
                 (HEADER, r'\[board\] must name'),
                 (HEADER + board + '[board.spi."mcu.spi"]\nmin_divider = 2\n',
                  'input_delay_ns requires a device and trace delay budget'),
                 (HEADER.replace('cpu = 25', 'cpu = 0') + board, 'positive number of MHz'),
                 (HEADER + '[nets.x]\ndirection = "input"\nto = ["mcu.gpio_in"]\n'
                  'sample_clock = []\n' + board, 'sample_clock must name a domain'),
                 (HEADER.replace(str(BASE), str(ROOT / 'absent.toml')) + board, 'missing SoC manifest'),
                 ('name = "Bad"\n' + HEADER.split('\n', 1)[1] + board, 'lowercase'),
                 (HEADER + 'tile_clocks = "cpu"\n' + board, 'tile_clocks must list one clock domain'),
                 (HEADER + 'tile_clocks = []\n' + board, 'tile_clocks must list one clock domain'),
                 (HEADER + 'tile_clocks = [1]\n' + board, 'tile_clocks must list one clock domain'),
                 (HEADER + 'tile_clocks = ["fast"]\n' + board, "names 'fast', which is not a domain in \\[clocks\\]"),
                 (HEADER + 'device_clocks = "cpu"\n' + board, 'device_clocks'),
                 (HEADER + 'device_clocks = { dma = "fast" }\n' + board,
                  "device_clocks.dma names 'fast', which is not a domain in \\[clocks\\]"))
        for text, message in cases:
            with self.subTest(message=message):
                with self.assertRaisesRegex(ValueError, message):
                    self.load(text)

    def test_instance_clock_references_must_be_declared(self):
        board = f'[board]\nplatform = "{fixture_board()}"\n'
        for key, clock in (('clock', 'cpu'), ('peripheral_clock', 'peripheral')):
            anchor = f'{key} = "{clock}"'
            self.assertEqual(HEADER.count(anchor), 1)
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, f'socs.mcu.{key}'):
                self.load(HEADER.replace(anchor, f'{key} = "absent"') + board)

    def test_tile_clocks_select_declared_domains_in_slot_order(self):
        board = f'[board]\nplatform = "{fixture_board()}"\n[board.pins]\n'
        _, spec, _, _ = self.load(HEADER + 'tile_clocks = ["peripheral"]\n' + board)
        self.assertEqual(spec.socs[0].tile_clocks, ('peripheral',))
        _, spec, _, _ = self.load(HEADER + board)
        self.assertEqual(spec.socs[0].tile_clocks, ())

    def test_domains_of_one_rate_merge_into_the_first(self):
        board = f'[board]\nplatform = "{fixture_board()}"\n[board.pins]\nuart_tx = {{ output = "mcu.uart_tx" }}\n'
        header = HEADER.replace('[socs.mcu]', 'accelerator = 25.0\n[socs.mcu]') + 'tile_clocks = ["accelerator"]\n'
        same = header.replace('cpu = 25', 'cpu = 100').replace('accelerator = 25.0', 'accelerator = 100.0')
        for text, clocks, merged in ((header, ['cpu', 'peripheral'], (('accelerator', 'cpu'),)),
                                     (same, ['cpu'], (('peripheral', 'cpu'), ('accelerator', 'cpu')))):
            with self.subTest(clocks=clocks):
                _, spec, selected, _ = self.load(text + 'device_clocks = { dma = "accelerator" }\n' + board)
                self.assertEqual([clock.name for clock in spec.clocks], clocks)
                self.assertEqual([source.domain for source in selected.clocks], clocks)
                self.assertEqual(spec.merged_clocks, merged)
                self.assertEqual(spec.socs[0].tile_clocks, ('cpu',))
                self.assertEqual(spec.socs[0].device_clocks, (('dma', 'cpu'),))
                self.assertEqual(spec.socs[0].peripheral_clock, clocks[-1])
                self.assertEqual([io.clock for io in spec.io], [clocks[-1]])

    def test_a_memory_controller_clock_keeps_its_own_domain(self):
        board = Board('demo', (ClockSource('cpu', 100), ClockSource('peripheral', 100), ClockSource('fast', 100)),
                      memory=MemoryBinding('mcu', 'controller.toml'))
        spec = System(socs=(SoC('mcu', 'soc.toml', 'cpu', 'fast'),),
                      clocks=(Clock('cpu'), Clock('peripheral'), Clock('fast')))
        merged, bound = merge_clocks(spec, board)
        self.assertEqual([clock.name for clock in merged.clocks], ['cpu', 'peripheral'])
        self.assertEqual([source.domain for source in bound.clocks], ['cpu', 'peripheral'])
        self.assertEqual((merged.socs[0].clock, merged.socs[0].peripheral_clock), ('cpu', 'peripheral'))


if __name__ == '__main__':
    unittest.main()
