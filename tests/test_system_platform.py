"""Exercise board integration boundaries with independently generated SoCs.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_system_platform"""
from dataclasses import replace
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import tempfile
import tomllib
import unittest
from unittest.mock import patch

from scripts.build import layout, system, system_platform
from scripts.build.system import Clock, IO, Route, SoC, System, SystemLayout, load_system
from scripts.build import implementation
from scripts.build.platforms import load_platform, platform_part, platform_path
from verification import check_system_netlist
from scripts.build.system_platform import ADC, SPI, Board, ClockSource, MemoryBinding, Pin, render_board

ROOT = Path(__file__).resolve().parents[1]
from tests.soc_inputs import (
    copy_configs,
    copy_sources,
    fixture_board,
    fixture_input,
    fixture_path,
    fixture_platform,
    parked_soc,
)
HAS_VERILATOR = bool(shutil.which(os.environ.get('VERILATOR', 'verilator')))


@unittest.skipUnless(HAS_VERILATOR, 'Verilator preprocessor unavailable')
class SystemPlatformTests(unittest.TestCase):
    """Validate clock realization, physical slices, reset behavior and generated board Tcl."""

    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.fixture = Path(directory.name)
        copy_configs(cls.fixture)
        copy_sources(cls.fixture)

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        shutil.copytree(self.fixture / 'configs', self.root / 'configs')
        (self.root / 'source').symlink_to(self.fixture / 'source', target_is_directory=True)
        for name in ('boot', 'verification', 'testbench', 'thirdparty', 'scripts'):
            (self.root / name).symlink_to(ROOT / name, target_is_directory=True)
        for module in (layout, system):
            root_patch = patch.object(module, 'ROOT', self.root)
            root_patch.start()
            self.addCleanup(root_patch.stop)
        # Parked SoCs take their ROM image from simulation and need no board service.
        self.parked = parked_soc('cacheless', self.root, root=self.root)
        self.spec = System(
            socs=(SoC('left', self.parked, 'cpu', 'peripheral'),
                  SoC('right', self.parked, 'cpu', 'peripheral')),
            clocks=(Clock('cpu'), Clock('peripheral')))
        self.board = Board(fixture_board(), (ClockSource('cpu', 50), ClockSource('peripheral', 100)))
        self.platform = load_platform(platform_path(self.board.platform))[0]
        self.clock = self.platform['system_clock']
        self.sequence = 0

    def build(self, spec=None, **options):
        self.sequence += 1
        return SystemLayout(spec or self.spec, output=self.root / f'output{self.sequence}',
                            synthesis=options.pop('synthesis', True), board=options.pop('board', self.board),
                            **options)

    def reject(self, selected, board, message):
        with self.assertRaisesRegex(ValueError, message):
            render_board(selected, board)
        self.assertFalse((selected.generated / 'board').exists())

    def uart_spec(self):
        return replace(self.spec,
                       io=(IO('rx', 'input'), IO('tx0', 'output', clock='peripheral'),
                           IO('tx1', 'output', clock='peripheral')),
                       routes=(Route('rx', 'left', 'uart_rx'), Route('rx', 'right', 'uart_rx'),
                               Route('tx0', 'left', 'uart_tx'), Route('tx1', 'right', 'uart_tx')))

    def gpio_spec(self):
        original = (fixture_path('cacheless', root=self.root)).read_text()
        service = 'boot_service = "../boot/service.toml"'
        self.assertIn(service, original)
        (self.root / 'configs/gpio.toml').write_text(original.replace(service, 'boot_service = false') + f'''
[peripherals.gpio_a]
component = "../{fixture_input("scalar", "peripherals", "gpio_a", "component").relative_to(ROOT)}"
connections = {{ gpio_in = "gpio_in", gpio_out = "gpio_out", gpio_oe = "gpio_oe" }}
''')
        return replace(self.spec, socs=tuple(replace(soc, config='gpio') for soc in self.spec.socs))

    def test_clock_bindings_are_complete_known_and_unique(self):
        selected = self.build()
        for clocks, message in (
                ((ClockSource('cpu', 50),), 'Every system clock'),
                ((*self.board.clocks, ClockSource('absent', 50)), 'unknown or duplicate'),
                ((*self.board.clocks, ClockSource('cpu', 50)), 'unknown or duplicate')):
            with self.subTest(clocks=clocks):
                self.reject(selected, replace(self.board, clocks=clocks), message)

    def test_requested_mhz_validation_and_realization(self):
        selected = self.build()
        vco = self.clock['vco_hz'] / 1_000_000
        low, high = self.clock['min_divider'], self.clock['max_divider']
        for mhz in (0, -1, True, '50', None, float('nan'), float('inf'), float('-inf')):
            with self.subTest(mhz=mhz):
                board = replace(self.board, clocks=(ClockSource('cpu', mhz), self.board.clocks[1]))
                self.reject(selected, board, 'finite positive number')
        for mhz in (vco / (high + 1), vco / (low - 1), 10**500):
            with self.subTest(mhz=mhz):
                board = replace(self.board, clocks=(ClockSource('cpu', mhz), self.board.clocks[1]))
                self.reject(selected, board, 'outside the supported')
        near = low + 3
        mhz = vco / (near + 0.5)
        with self.assertRaisesRegex(ValueError, 'cannot be generated exactly') as error:
            render_board(selected, replace(self.board, clocks=(ClockSource('cpu', mhz), self.board.clocks[1])))
        for label, divider in (('lower', near + 1), ('higher', near)):
            alternative = vco / divider
            self.assertIn(f'{label}: {alternative:.15g} MHz (cpu = {alternative:.15g} in [clocks])',
                          str(error.exception))
        self.assertIn('No synthesis was run', str(error.exception))
        for divider in (low, high, near, near + 1):
            mhz = vco / divider
            with self.subTest(mhz=mhz):
                board = replace(self.board, clocks=(ClockSource('cpu', mhz), self.board.clocks[1]))
                result = render_board(selected, board)
                self.assertIn(f'.CLKOUT0_DIVIDE_F({divider}.0)', result['source'].read_text())
                clock = json.loads(result['manifest'].read_text())['board']['clocks'][0]
                self.assertEqual(clock, {'domain': 'cpu', 'mhz': mhz})

    def test_clock_capacity_is_independent_of_soc_count(self):
        capacity = self.clock['max_generated_domains']
        vco = self.clock['vco_hz'] / 1_000_000
        reference = self.clock['input_hz'] / 1_000_000
        domains = tuple(Clock(f'cpu{i}') for i in range(capacity)) + (Clock('peripheral'),)
        socs = tuple(SoC(f'soc{i}', self.parked, f'cpu{i % capacity}', 'peripheral')
                     for i in range(capacity + 1))
        selected = self.build(System(socs=socs, clocks=domains))
        dividers = [n for n in range(self.clock['min_divider'], self.clock['max_divider'] + 1)
                    if vco / n != reference][:capacity + 1]
        clocks = tuple(ClockSource(f'cpu{i}', vco / divider) for i, divider in enumerate(dividers[:-1]))
        clocks += (ClockSource('peripheral', reference),)
        source = render_board(selected, replace(self.board, clocks=clocks))['source'].read_text()
        self.assertIn(f'.CLKOUT{capacity - 1}_DIVIDE({dividers[-2]})', source)
        self.assertIn(f".soc{capacity}_dbg_addr('0)", source)
        self.assertIn(f".soc{capacity}_dbg_write(1'b0)", source)
        self.assertIn(f".soc{capacity}_dbg_data_in('0)", source)
        excessive = self.build(System(socs=socs[:1], clocks=domains + (Clock('extra'),)))
        self.reject(excessive, replace(self.board, clocks=clocks + (ClockSource('extra', vco / dividers[-1]),)),
                    f'at most {capacity} generated clock domains')

    def test_composed_debug_addresses_follow_each_installed_ram(self):
        from scripts.build.registers import copy_map

        memory = self.root / 'larger-memory.toml'
        copy_map(self.root / fixture_input('scalar', 'memory').relative_to(ROOT), memory)
        original = memory.read_text()
        size = tomllib.loads(original)['ram_bytes']
        larger = size * 2
        edited, count = re.subn(r'^ram_bytes = [^\n]+', f'ram_bytes = {larger}', original, flags=re.M)
        self.assertEqual(count, 1)
        memory.write_text(edited)
        config = self.root / 'larger.toml'
        config.write_text(f'extends = {json.dumps(self.parked)}\nmemory = {json.dumps(str(memory))}\n')
        spec = replace(self.spec, comparative=False,
                       socs=(self.spec.socs[0], replace(self.spec.socs[1], config=str(config))))
        selected = self.build(spec)
        top = (selected.generated / 'prism_system.sv').read_text()
        self.assertIn(f'input wire [{(size // 4 - 1).bit_length() - 1}:0] left_dbg_addr', top)
        self.assertIn(f'input wire [{(larger // 4 - 1).bit_length() - 1}:0] right_dbg_addr', top)
        self.assertIn('.dbg_write(right_dbg_write)', top)

    def test_platform_declares_reference_pads_and_generated_clock_grid(self):
        parent = platform_path(self.board.platform)
        manifest = self.root / 'fixture-platform.toml'
        fragment = self.root / 'clock.xdc'
        fragment.write_text('set_property PACKAGE_PIN A1 [get_ports OSC]\n')
        manifest.write_text(f'extends = {json.dumps(str(parent))}\n'
                            '[system_clock]\ninput_port = "OSC"\nreset_port = "RESET_N"\n'
                            'input_hz = 80000000\nvco_hz = 800000000\nmin_divider = 5\nmax_divider = 40\n'
                            'max_generated_domains = 2\nconstraints = ["clock.xdc"]\n')
        board = replace(self.board, platform='fixture',
                        clocks=(ClockSource('cpu', 80), ClockSource('peripheral', 40)))
        selected = self.build()
        with patch.object(system_platform, 'platform_path', return_value=manifest), \
                patch.object(check_system_netlist, 'platform_path', return_value=manifest):
            result = render_board(selected, board)
            declaration = json.loads(result['manifest'].read_text())['board']
            spec = json.loads((selected.generated / 'manifest.json').read_text())
            audit = '\n'.join(check_system_netlist.audit_script(self.root / 'checkpoint', declaration, spec, self.root))
            source, xdc = (result[key].read_text() for key in ('source', 'xdc'))
            fragment.write_text('create_clock -period 10 [get_ports {OSC}]\n')
            with self.assertRaisesRegex(ValueError, 'clock.xdc: remove create_clock on OSC; .*input_hz sets its period'):
                render_board(selected, board)
        self.assertEqual(xdc.count('create_clock'), 1)
        self.assertIn('create_clock -name board_clk -period 12.500 [get_ports OSC]\n', xdc)
        self.assertIn('input wire OSC, RESET_N', source)
        self.assertIn('.CLKIN1_PERIOD(12.5)', source)
        self.assertIn('.CLKOUT0_DIVIDE_F(20.0)', source)
        self.assertIn('assign domain_cpu_clk = OSC;', source)
        self.assertIn('set_false_path -from [get_ports RESET_N]', xdc)
        self.assertIn('assert_board_constraints OSC', audit)
        self.assertIn('[get_ports -quiet {RESET_N}]', audit)
        self.assertIn('[get_pins {clock_buffer_peripheral/O}]', audit)

    def test_reset_active_level_sets_release_and_clock_manager_reset(self):
        # The 50-MHz cpu domain needs the clock manager, so both reset uses appear.
        manifest = self.root / 'reset-platform.toml'
        parent = json.dumps(str(platform_path(self.board.platform)))
        rejected = self.build()
        with patch.object(system_platform, 'platform_path', return_value=manifest):
            for value in ('"HIGH"', '"active_low"', 'true', '0'):
                with self.subTest(value=value):
                    manifest.write_text(f'extends = {parent}\n[system_clock]\nreset_active = {value}\n')
                    self.reject(rejected, self.board, 'reset_active must be "low" or "high"')
            selected = self.build()
            for level, released, asserted in ((None, 'BOARD_RESET', '!BOARD_RESET'),
                                              ('low', 'BOARD_RESET', '!BOARD_RESET'),
                                              ('high', '!BOARD_RESET', 'BOARD_RESET')):
                with self.subTest(level=level):
                    manifest.write_text(f'extends = {parent}\n[system_clock]\nreset_port = "BOARD_RESET"\n' +
                                        (f'reset_active = "{level}"\n' if level else ''))
                    result = render_board(selected, self.board)
                    source = result['source'].read_text()
                    self.assertIn(f"input wire {self.clock['input_port']}, BOARD_RESET", source)
                    self.assertIn(f'wire reset_ready = {released} && locked;', source)
                    self.assertIn(f'.RST({asserted})', source)
                    self.assertIn('set_false_path -from [get_ports BOARD_RESET]', result['xdc'].read_text())

    def test_soc_ram_without_a_storage_primitive_is_not_audited(self):
        soc, = self.spec.socs[:1]
        config = layout.Layout(soc.config, build_root=self.root / 'ram-source')
        ram = config.soc_components['ram'][0]
        declared = tomllib.loads(ram.read_text())
        entry = declared['entrypoints']['component']
        files = json.dumps([str(ram.parent / name) for name in entry['files']])
        dependencies = json.dumps([str(ram.parent / name) for name in declared['dependencies']])
        component = self.root / 'ram.toml'
        component.write_text(f'name = "unaudited_ram"\nfiles = {files}\ndependencies = {dependencies}\n[interfaces]\n'
                             f"memory = {json.dumps(declared['interfaces']['memory'])}\n"
                             '[entrypoints.component]\n'
                             f"top = {json.dumps(entry['top'])}\nfiles = {files}\n")
        variant = self.root / 'ram-soc.toml'
        variant.write_text(f'extends = {json.dumps(soc.config)}\n[components]\nram = "ram.toml"\n')
        spec = replace(self.spec, socs=(soc, replace(self.spec.socs[1], config=str(variant))))
        selected = self.build(spec)
        result = render_board(selected, self.board)
        declaration = json.loads(result['manifest'].read_text())['board']
        record = json.loads((selected.generated / 'manifest.json').read_text())
        audit = '\n'.join(check_system_netlist.audit_script(self.root / 'checkpoint', declaration, record, self.root))
        primitive = declared['capabilities']['storage_primitive']
        self.assertIn(f'REF_NAME =~ {primitive}', audit)
        self.assertEqual(audit.count(f'REF_NAME =~ {primitive}'), 1)
        self.assertIn('NAME =~ system_i/left/', audit)

    def test_standalone_platform_requires_a_selection(self):
        with self.assertRaisesRegex(ValueError, 'PLATFORM') as error:
            platform_part()
        for path in (ROOT / 'source/platform').iterdir():
            if (path / 'platform.toml').is_file():
                self.assertIn(path.name, str(error.exception))
        self.assertEqual(platform_part(self.board.platform), self.platform['part'])

    def test_physical_resource_and_direction_contracts(self):
        selected = self.build(self.uart_spec())
        for pin, message in (
                (Pin('absent', input='rx'), 'physical resource is unavailable'),
                (Pin('uart_rx', input='absent'), 'system IO is unavailable'),
                (Pin('uart_rx', output='tx0'), 'output is unsupported'),
                (Pin('uart_tx', input='rx'), 'input is unsupported'),
                (Pin('uart_rx', input='tx0'), 'wrong system IO direction'),
                (Pin('leds', output='tx0', enable='tx1'), 'enable is unsupported'),
                (Pin('ja', enable='tx0'), 'connect an input or output'),
                (Pin('ja', input='rx', enable='tx0'), 'output enable requires an output')):
            with self.subTest(pin=pin):
                self.reject(selected, replace(self.board, pins=(pin,)), message)

    def test_physical_ports_must_be_non_keyword_identifiers(self):
        # A resource port becomes a board-top port name.
        for port in ('wire', 'endcase', '2leds', ''):
            data = {'resources': {'pads': {'port': port, 'width': 1, 'directions': ['output']}}}
            with self.subTest(port=port), self.assertRaisesRegex(ValueError, 'non-keyword RTL identifier ports'):
                system_platform._physical_resources(data)
        data = {'resources': {'pads': {'port': 'pads_out', 'width': 1, 'directions': ['output']}}}
        self.assertIn('pads', system_platform._physical_resources(data))

    def test_physical_ports_cannot_reuse_board_adapter_names(self):
        # The cpu domain at 50 MHz needs an MMCM; switches feed a sampled input.
        spec = replace(self.gpio_spec(),
                       io=(IO('shared', 'input', 8, 'peripheral'),
                           IO('out0', 'output', 8, 'peripheral'), IO('oe0', 'output', 8, 'peripheral')),
                       routes=(Route('shared', 'left', 'gpio_in'), Route('out0', 'left', 'gpio_out'),
                               Route('oe0', 'left', 'gpio_oe')))
        board = replace(self.board, pins=(Pin('switches', input='shared'), Pin('ja', output='out0', enable='oe0')))
        platform = self.root / 'platform'
        shutil.copytree(fixture_platform().parent, platform)
        manifest = platform / 'platform.toml'
        original = manifest.read_text()
        anchor = '[resources.ja]\nport = "ja"\n'
        self.assertEqual(original.count(anchor), 1)
        with patch.object(system_platform, 'platform_path', return_value=manifest):
            for port in (self.clock['input_port'], self.clock['reset_port'], 'locked', 'reset_ready', 'system_i', 'clock_manager',
                         'feedback', 'domain_cpu_clk', 'domain_peripheral_n_rst', 'domain_cpu_release',
                         'clock_buffer_cpu', 'io_shared', 'sample_shared_meta'):
                with self.subTest(port=port):
                    manifest.write_text(original.replace(anchor, f'[resources.ja]\nport = "{port}"\n'))
                    self.reject(self.build(spec), board, f'Board adapter names collide: {port};')
            # Rejection is by exact name: without an MMCM, clock_manager is free.
            manifest.write_text(original.replace(anchor, '[resources.ja]\nport = "clock_manager"\n'))
            unmanaged = replace(board, clocks=(ClockSource('cpu', 100), ClockSource('peripheral', 100)))
            source = render_board(self.build(spec), unmanaged)['source'].read_text()
            self.assertIn('inout wire [7:0] clock_manager', source)
            self.assertNotIn('MMCME2_BASE', source)
            manifest.write_text(original.replace(anchor, '[resources.ja]\nport = "domain_cpu"\n'))
            source = render_board(self.build(spec), board)['source'].read_text()
            self.assertIn('inout wire [7:0] domain_cpu', source)

    def example(self, fixture, pins, cpu=25):
        """Load a one-SoC system manifest whose SoC parks its ROM (no loader build)."""
        manifest = parked_soc(fixture, self.root)
        path = self.root / f'{fixture}-system.toml'
        path.write_text(f'name = "{fixture}"\n[clocks]\ncpu = {cpu}\nperipheral = 100\n'
                        f'[socs.mcu]\nmanifest = "{manifest}"\nclock = "cpu"\nperipheral_clock = "peripheral"\n'
                        f'[board]\nplatform = "{fixture_board()}"\n[board.pins]\n' + pins)
        _, spec, board, _ = load_system(path)
        return spec, board

    def test_two_bank_example_routes_inputs_and_cpu_controlled_enables(self):
        spec, board = self.example('extended_devices',
                                   'ja = { input = "mcu.gpio_in", output = "mcu.gpio_out", enable = "mcu.gpio_oe" }\n'
                                   'jb = { input = "mcu.gpio_b_in", output = "mcu.gpio_b_out", enable = "mcu.gpio_b_oe" }\n')
        selected = self.build(spec)
        source = render_board(selected, board)['source'].read_text()
        self.assertIn('inout wire [7:0] ja', source)
        self.assertIn('inout wire [7:0] jb', source)
        for prefix, pad in (('gpio', 'ja'), ('gpio_b', 'jb')):
            self.assertIn(f'assign io_mcu_{prefix}_in = {pad}[7:0];', source)
            for bit in range(8):
                self.assertIn(f'assign {pad}[{bit}] = '
                              f'io_mcu_{prefix}_oe[{bit}] ? '
                              f'io_mcu_{prefix}_out[{bit}] : 1\'bz;', source)

    def test_switch_example_routes_native_gpio_input_and_led_output(self):
        spec, board = self.example('routed_gpio', 'switches = { input = "mcu.gpio_in" }\n'
                                   'leds = { output = "mcu.gpio_out" }\n', cpu=10)
        selected = self.build(spec)
        result = render_board(selected, board)
        source = result['source'].read_text()
        self.assertIn('input wire [7:0] sw', source)
        self.assertIn('assign io_mcu_gpio_in = sw[7:0];', source)
        self.assertIn('.gpio_in(mcu_gpio_in)', selected.sources[-1].read_text())
        self.assertIn('assign led[7] = io_mcu_gpio_out[7];', source)
        for fragment in self.platform['resources']['switches']['constraints']:
            self.assertIn(Path(fragment).read_text(), result['xdc'].read_text())
        self.reject(self.build(spec), replace(board, pins=(Pin('switches', output='mcu_gpio_out'),)),
                    'switches: output is unsupported; supported directions: input')

    def test_pwm_example_maps_logical_slices_to_three_connectors(self):
        pins = ''.join(f'{pad} = {{ output = "mcu.pwm_out", enable = "mcu.pwm_oe", source_bit = {8 * index}, width = 8 }}\n'
                       for index, pad in enumerate(('ja', 'jb', 'jc')))
        spec, board = self.example('extended_devices', pins)
        selected = self.build(spec)
        source = render_board(selected, board)['source'].read_text()
        for timer_index, pad in enumerate(('ja', 'jb', 'jc')):
            for bit in range(8):
                channel = timer_index * 8 + bit
                self.assertIn(f'assign {pad}[{bit}] = '
                              f'io_mcu_pwm_oe[{channel}] ? io_mcu_pwm_out[{channel}] : 1\'bz;', source)
        for value in (-1, True, 1.0):
            pins = (Pin('ja', output='mcu_pwm_out', enable='mcu_pwm_oe', source_bit=value, width=8),)
            self.reject(self.build(spec), replace(board, pins=pins), 'source_bit must be')
        for value in (0, -1, True, 1.0):
            pins = (Pin('ja', output='mcu_pwm_out', enable='mcu_pwm_oe', width=value),)
            self.reject(self.build(spec), replace(board, pins=pins), 'width must be')

    def test_input_slices_require_complete_disjoint_logical_coverage(self):
        spec = replace(self.gpio_spec(), io=(IO('inputs', 'input', width=8),),
                       routes=(Route('inputs', 'left', 'gpio_in'),))
        selected = self.build(spec)
        pins = (Pin('ja', input='inputs', width=4),
                Pin('jb', input='inputs', source_bit=4, width=4))
        source = render_board(selected, replace(self.board, pins=pins))['source'].read_text()
        self.assertIn('assign io_inputs[3:0] = ja[3:0];', source)
        self.assertIn('assign io_inputs[7:4] = jb[3:0];', source)
        self.reject(self.build(spec), replace(self.board, pins=pins[:1]), 'Every declared system IO')
        self.reject(self.build(spec), replace(self.board, pins=(pins[0], replace(pins[1], source_bit=3))),
                    'multiple physical input drivers')

    def test_clocked_input_slice_samples_have_unique_registers(self):
        spec = replace(self.gpio_spec(),
                       io=(IO('inputs', 'input', 8, 'peripheral'),
                           IO('inputs_4', 'input', 8, 'peripheral')),
                       routes=(Route('inputs', 'left', 'gpio_in'),
                               Route('inputs_4', 'right', 'gpio_in')))
        pins = (Pin('ja', input='inputs', width=4),
                Pin('jb', input='inputs', source_bit=4, width=4),
                Pin('jc', input='inputs_4'))
        source = render_board(self.build(spec), replace(self.board, pins=pins))['source'].read_text()
        declarations = re.findall(r'logic(?: \[[^]]+\])? (sample_\w+_meta), (sample_\w+_sync);', source)
        registers = [name for pair in declarations for name in pair]
        self.assertEqual(len(registers), 6)
        self.assertEqual(len(set(registers)), len(registers), 'each input slice needs private sampler registers')

    def test_physical_slice_offsets_are_bounded_integers(self):
        selected = self.build(self.uart_spec())
        for bit in (-1, True, 1.0, '0'):
            with self.subTest(bit=bit):
                self.reject(selected, replace(self.board, pins=(Pin('ja', output='tx0', bit=bit),)),
                            'bit offset must be a nonnegative integer')
        self.reject(selected, replace(self.board, pins=(Pin('ja', output='tx0', bit=8),)),
                    'physical slice exceeds resource width')

    def test_bidirectional_signal_widths_must_agree(self):
        spec = replace(self.gpio_spec(),
                       io=(IO('out', 'output', 8, 'peripheral'), IO('enable', 'output', clock='peripheral')),
                       routes=(Route('out', 'left', 'gpio_out'), Route('enable', 'right', 'uart_tx')))
        selected = self.build(spec)
        self.reject(selected, replace(self.board, pins=(Pin('ja', output='out', enable='enable'),)),
                    'input, output and enable widths must agree')

    def test_overlapping_output_slices_are_rejected(self):
        selected = self.build(self.uart_spec())
        self.reject(selected, replace(self.board, pins=(Pin('ja', output='tx0'), Pin('ja', output='tx1'))),
                    'overlapping physical output drivers')

    def test_every_declared_input_and_output_requires_a_pin(self):
        selected = self.build(self.uart_spec())
        pins = (Pin('uart_rx', input='rx'), Pin('ja', output='tx0'), Pin('jb', output='tx1'))
        for missing in (0, 1):
            with self.subTest(missing=missing):
                self.reject(selected, replace(self.board, pins=pins[:missing] + pins[missing + 1:]),
                            'Every declared system IO must be connected')

    def test_synchronous_spi_input_still_requires_external_timing_adapter(self):
        # System routing permits a same-domain SPI connection; a raw pad does
        # not provide that synchronous contract, even with a level sampler.
        spec = replace(self.spec, io=(IO('miso', 'input', clock='peripheral'),),
                       routes=(Route('miso', 'left', 'spi_miso'),))
        selected = self.build(spec)
        self.reject(selected, replace(self.board, pins=(Pin('ja', input='miso'),)),
                    'physical input needs a reviewed asynchronous-input adapter')

    def board_io_example(self):
        spec, board = self.example('extended_devices',
            'scl = { resource = "ja", bit = 0, input = "mcu.i2c_scl_in", drive_low = "mcu.i2c_scl_low" }\n'
            'sda = { resource = "ja", bit = 1, input = "mcu.i2c_sda_in", drive_low = "mcu.i2c_sda_low" }\n'
            'sck = { resource = "jb", bit = 0, output = "mcu.spi_sck" }\n'
            'cs = { resource = "jb", bit = 1, output = "mcu.spi_cs_n" }\n'
            'mosi = { resource = "jb", bit = 2, output = "mcu.spi_mosi" }\n'
            'miso = { resource = "jb", bit = 3, input = "mcu.spi_miso" }\n'
            'dq = { resource = "jb", bit = 4, input = "mcu.qspi_dq_in", '
            'output = "mcu.qspi_dq_out", enable = "mcu.qspi_dq_oe" }\n'
            '[board.spi."mcu.spi"]\nmin_divider = 2\ninput_delay_ns = 5\n'
            '[board.adc]\nresource = "jxadc"\nperipheral = "mcu.adc"\n')
        return spec, board

    def test_i2c_pads_drive_zero_release_and_return_resolved_levels(self):
        spec, board = self.board_io_example()
        result = render_board(self.build(spec, board=board), board)
        source = result['source'].read_text()
        for index, name in enumerate(('scl', 'sda')):
            self.assertIn(f"IOBUF open_drain_{index}_0(.IO(ja[{index}]), .I(1'b0), "
                          f'.T(!io_mcu_i2c_{name}_low), '
                          f'.O(pad_input_{index}));', source)
            self.assertIn(f'assign io_mcu_i2c_{name}_in = pad_input_{index};', source)
            self.assertNotIn(f'assign ja[{index}] =', source)
        self.assertEqual(result['xdc'].read_text().count('/pins/ja.xdc'), 1)
        self.assertNotIn('PULLUP', result['xdc'].read_text())

    def test_open_drain_rejects_wrong_direction_pads_conflicts_and_missing_feedback(self):
        spec, board = self.board_io_example()
        selected = self.build(spec, board=board)
        scl = board.pins[0]
        for pin, message in ((replace(scl, resource='leds'), 'drive_low requires'),
                             (replace(scl, input=None), 'drive_low requires'),
                             (replace(scl, output=scl.drive_low), 'drive_low requires'),
                             (replace(scl, drive_low=scl.input), 'wrong system IO direction')):
            with self.subTest(pin=pin):
                with self.assertRaisesRegex(ValueError, message):
                    render_board(selected, replace(board, pins=(pin, *board.pins[1:])))
        with self.assertRaisesRegex(ValueError, 'overlapping physical output'):
            render_board(selected, replace(board, pins=(*board.pins, replace(board.pins[2], resource='ja'))))

    def test_spi_returns_have_source_synchronous_constraints_without_sampler_latency(self):
        spec, board = self.board_io_example()
        selected = self.build(spec, board=board)
        result = render_board(selected, board)
        source, xdc = result['source'].read_text(), result['xdc'].read_text()
        self.assertIn('assign io_mcu_spi_miso = jb[3];', source)
        self.assertIn('assign io_mcu_qspi_dq_in = jb[7:4];', source)
        self.assertIn('OBUF spi_clock_0(.I(io_mcu_spi_sck), .O(jb[0]));', source)
        self.assertNotIn('sample_mcu_spi_miso', source)
        self.assertNotIn('sample_mcu_qspi_dq_in', source)
        self.assertIn('-divide_by 4 [get_ports {jb[0]}]', xdc)
        for bit in range(3, 8):
            self.assertNotIn(f'set_false_path -from [get_ports {{jb[{bit}]}}]', xdc)
        for fragment in ('set_input_delay -clock board_spi_0 -clock_fall -max 5',
                         'set_input_delay -clock board_spi_0 -clock_fall -min 0',
                         'set_multicycle_path 2 -setup -end', 'set_multicycle_path 1 -hold -end'):
            self.assertIn(fragment, xdc)
        fastest = replace(board, spi=(SPI('mcu', 'spi', 1, 2.5),))
        xdc = render_board(selected, fastest)['xdc'].read_text()
        self.assertIn('-divide_by 2 [get_ports {jb[0]}]', xdc)
        self.assertNotIn('set_multicycle_path', xdc)
        slower = replace(board, clocks=(board.clocks[0], ClockSource('peripheral', 50)),
                         spi=(SPI('mcu', 'spi', 2, 25),))
        xdc = render_board(selected, slower)['xdc'].read_text()
        self.assertIn('-source [get_pins {clock_buffer_peripheral/O}]', xdc)
        self.assertIn('-clock_fall -max 25', xdc)

    def test_spi_timing_rejects_bad_budgets_missing_sck_and_mismatched_quad_pads(self):
        spec, board = self.board_io_example()
        selected = self.build(spec, board=board)
        for divider, delay, message in ((0, 5, 'min_divider'), (True, 5, 'min_divider'),
                                         (1.5, 5, 'min_divider'), (2, -1, 'input_delay_ns'),
                                         (2, float('nan'), 'input_delay_ns'), (2, True, 'input_delay_ns'),
                                         (2, 20, 'half-period')):
            with self.subTest(divider=divider, delay=delay):
                with self.assertRaisesRegex(ValueError, message):
                    render_board(selected, replace(board, spi=(SPI('mcu', 'spi', divider, delay),)))
        for pins, message in ((tuple(pin for i, pin in enumerate(board.pins) if i != 2), 'one driven SCK'),
                              ((*board.pins[:-1], replace(board.pins[-1], enable=None)), 'same controller')):
            with self.assertRaisesRegex(ValueError, message):
                render_board(selected, replace(board, pins=pins))
        with self.assertRaisesRegex(ValueError, 'board.spi timing'):
            self.build(spec, board=replace(board, spi=()))

    def test_adc_resource_connects_coherent_bundle_and_tracks_adapter_inputs(self):
        spec, board = self.board_io_example()
        selected = self.build(spec, board=board)
        result = render_board(selected, board)
        source, tcl, xdc = (result[key].read_text() for key in ('source', 'tcl', 'xdc'))
        resource = self.platform['resources'][board.adc.resource]
        adapter = Path(resource['adapter'])
        declaration = tomllib.loads(adapter.read_text())
        entry = declaration['entrypoints']['adapter']
        self.assertIn(f"input wire [{resource['width'] - 1}:0] {resource['port']}", source)
        self.assertIn(f"{entry['top']} adc_adapter(", source)
        for bit, pin in enumerate(declaration['adapter_pins']['pad_ports']):
            self.assertIn(f".{pin}({resource['port']}[{bit}])", source)
        for pin in ('adc_sample', 'adc_sample_channel', 'adc_sample_valid', 'adc_enable', 'adc_channel_select'):
            self.assertIn(f'.{pin}(io_board_adc_{pin})', source)
            self.assertIn(f'.{pin}(board_adc_{pin})', selected.sources[-1].read_text())
        inputs = json.loads(result['manifest'].read_text())['inputs']
        for file in entry['files']:
            path = str(adapter.parent / file)
            self.assertIn(path, tcl)
            self.assertIn(path, inputs)
        for fragment in resource['constraints']:
            self.assertIn(Path(fragment).read_text(), xdc)
        faster = replace(board, clocks=(board.clocks[0], ClockSource('peripheral', 125)))
        with self.assertRaisesRegex(ValueError, 'requires a peripheral clock of'):
            render_board(selected, faster)
        for unit in (entry['top'], result['top']):
            selected.upstream_units = {unit}
            with self.subTest(unit=unit), \
                    self.assertRaisesRegex(ValueError, f'Prism and upstream .* same design units: {unit}'):
                render_board(selected, board)

    def test_adc_rejects_digital_resource_uninstalled_consumer_and_raw_analog_pin(self):
        spec, board = self.board_io_example()
        selected = self.build(spec, board=board)
        with self.assertRaisesRegex(ValueError, 'ADC adapter resource'):
            render_board(selected, replace(board, adc=ADC('ja', 'mcu', 'adc')))
        with self.assertRaisesRegex(ValueError, 'requires prism_adc_sample_v1'):
            self.build(spec, board=replace(board, adc=ADC('jxadc', 'mcu', 'spi')))
        with self.assertRaisesRegex(ValueError, 'analog resource requires board.adc'):
            render_board(selected, replace(board, pins=(*board.pins, Pin('jxadc', input='mcu_spi_miso'))))

    def test_output_enable_and_value_require_same_reset_domain(self):
        spec = self.gpio_spec()
        spec = replace(spec, clocks=spec.clocks + (Clock('other'),),
                       socs=(spec.socs[0], replace(spec.socs[1], peripheral_clock='other')),
                       io=(IO('out', 'output', 8, 'peripheral'), IO('enable', 'output', 8, 'other')),
                       routes=(Route('out', 'left', 'gpio_out'), Route('enable', 'right', 'gpio_oe')))
        selected = self.build(spec)
        self.reject(selected, replace(self.board, clocks=self.board.clocks + (ClockSource('other', 100),),
                                     pins=(Pin('ja', output='out', enable='enable'),)),
                    'output and enable require the same clock domain')

    def test_shared_sample_private_outputs_and_state_controlled_pads(self):
        spec = replace(self.gpio_spec(),
                       io=(IO('shared', 'input', 8, 'peripheral'),
                           IO('out0', 'output', 8, 'peripheral'), IO('oe0', 'output', 8, 'peripheral'),
                           IO('out1', 'output', 8, 'peripheral'), IO('oe1', 'output', 8, 'peripheral')),
                       routes=(Route('shared', 'left', 'gpio_in'), Route('shared', 'right', 'gpio_in'),
                               Route('out0', 'left', 'gpio_out'), Route('oe0', 'left', 'gpio_oe'),
                               Route('out1', 'right', 'gpio_out'), Route('oe1', 'right', 'gpio_oe')))
        selected = self.build(spec)
        result = render_board(selected, replace(self.board, pins=(Pin('switches', input='shared'),
                               Pin('ja', output='out0', enable='oe0'), Pin('jb', output='out1', enable='oe1'))))
        source = result['source'].read_text()
        self.assertEqual(source.count('sample_shared_meta, sample_shared_sync;'), 1)
        self.assertIn("if (!domain_peripheral_n_rst) begin sample_shared_meta <= '0;", source)
        self.assertIn("assign ja[0] = io_oe0[0] ? io_out0[0] : 1'bz;", source)
        self.assertIn("assign jb[7] = io_oe1[7] ? io_out1[7] : 1'bz;", source)
        top = selected.sources[-1].read_text()
        self.assertEqual(top.count('.gpio_in(shared)'), 2)
        self.assertIn('.gpio_out(out0)', top)
        self.assertIn('.gpio_out(out1)', top)

    def external_ram_example(self):
        """Bind a parked external-RAM SoC to a probe controller with generated IP and init files."""
        storage = fixture_path('soc', section='external_storage', root=self.root)
        spec = System(socs=(SoC('mcu', parked_soc(str(storage), self.root, root=self.root), 'cpu', 'cpu'),),
                      clocks=(Clock('cpu'),))
        controller = self.root / 'controller/component.toml'
        controller.parent.mkdir()
        (controller.parent / 'probe_controller.sv').write_text('module probe_controller; endmodule\n')
        for name in ('pins.xdc', 'ip.tcl', 'ip.prj', 'calibration.mem'):
            (controller.parent / name).write_text(f'# probe {name}\n')
        controller.write_text(f'''name = "probe_controller"
part = {json.dumps(self.platform['part'])}
[interfaces]
memory = "prism_external_ram64_v1"
[entrypoints.adapter]
top = "probe_controller"
files = ["probe_controller.sv"]
[memory_controller]
input_hz = {self.clock['input_hz']}
user_hz = 80000000
capacity_bytes = 536870912
constraints = ["pins.xdc"]
init_files = ["calibration.mem"]
generate_ip = "ip.tcl"
ip_inputs = ["ip.prj"]
[pads]
data_pad = {{ direction = "inout", width = 16 }}
strobe_pad = {{ direction = "output", width = 1 }}
''')
        board = Board(fixture_board(), (ClockSource('cpu', 80),), memory=MemoryBinding('mcu', str(controller)))
        return spec, board, controller

    def test_external_ram_controller_owns_cpu_clock_and_reset_readiness(self):
        spec, board, controller = self.external_ram_example()
        selected = self.build(spec, board=board)
        result = render_board(selected, board)
        source, xdc, synthesis = (result[key].read_text() for key in ('source', 'xdc', 'synthesis_tcl'))
        self.assertIn(f"wire reset_ready = {self.clock['reset_port']} && locked && storage_ready;", source)
        self.assertIn('(* KEEP = "TRUE" *) wire domain_cpu_clk;', source)
        self.assertNotIn('clock_buffer_cpu', source)
        self.assertNotIn(self.clock['primitive'], source)
        self.assertIn('probe_controller storage_controller(', source)
        for port in ('.mem_clk(domain_cpu_clk)', '.mem_ready(storage_ready)', ".cold_n_rst(1'b1)",
                     f".ref_clk({self.clock['input_port']})", '.data_pad(data_pad)', '.strobe_pad(strobe_pad)'):
            self.assertIn(port, source)
        self.assertIn('inout wire [15:0] data_pad', source)
        self.assertIn('output wire strobe_pad', source)
        for pin in selected.layouts['mcu'].memory_ports:
            self.assertIn(f'.{pin}(storage_{pin})', source)
            self.assertIn(f'.mcu_{pin}(storage_{pin})', source)
        self.assertIn('# probe pins.xdc', xdc)
        self.assertIn('set_false_path -to [get_pins -filter {REF_PIN_NAME == CLR} '
                      '-of_objects [get_cells {domain_*_release_reg[*]}]]', xdc)
        directory = controller.parent
        lines = synthesis.splitlines()
        first_read = next(index for index, line in enumerate(lines) if line.startswith('read_verilog'))
        for line in (f"source {{{directory / 'ip.tcl'}}}",
                     f"file copy -force {{{directory / 'calibration.mem'}}} $output", 'cd $output'):
            self.assertLess(lines.index(line), first_read)
        self.assertIn(f"read_verilog -sv {{{directory / 'probe_controller.sv'}}}", lines)
        self.assertIn('get_nets -quiet {domain_cpu_clk}', synthesis)
        inputs = json.loads(result['manifest'].read_text())['inputs']
        for name in ('component.toml', 'probe_controller.sv', 'pins.xdc', 'ip.tcl', 'ip.prj', 'calibration.mem'):
            self.assertIn(str(directory / name), inputs)
        declaration = json.loads(result['manifest'].read_text())['board']
        record = json.loads((selected.generated / 'manifest.json').read_text())
        audit = '\n'.join(check_system_netlist.audit_script(self.root / 'checkpoint', declaration, record, self.root))
        # Oscillator and reset inputs plus the controller's 16 + 1 pad bits.
        self.assertIn('if {[llength [get_ports]] != 19}', audit)
        self.assertIn('[get_ports -quiet {data_pad[*]}]] != 16', audit)
        self.assertIn('[get_ports -quiet {strobe_pad}]] != 1', audit)
        self.assertIn('set clocks [get_clocks -of_objects [get_nets {domain_cpu_clk}]]', audit)
        self.assertNotIn('clock_buffer_cpu', audit)

    def test_adapter_memories_come_from_the_board_architecture(self):
        spec, board, controller = self.external_ram_example()
        portable = next(iter(self.build(spec, board=board).layouts['mcu'].memory_primitives()))
        text = controller.read_text()
        self.assertEqual(text.count('[interfaces]'), 1)
        dependency = json.dumps(str(portable.parents[1] / 'component.toml'))
        controller.write_text(text.replace('[interfaces]', f'dependencies = [{dependency}]\n[interfaces]'))
        selected = self.build(spec, board=board)
        supplied, = selected.architecture.sources([portable], selected.layouts['mcu'].memory_primitives())
        self.assertNotEqual(supplied, portable)
        synthesis = render_board(selected, board)['synthesis_tcl'].read_text()
        self.assertEqual(synthesis.count(f'{{{supplied}}}'), 1)
        self.assertNotIn(str(portable), synthesis)
        selected.architecture = replace(selected.architecture, files={})
        shutil.rmtree(selected.generated / 'board')
        self.reject(selected, board, 'has no .* memory')

    def test_external_ram_controller_reserves_its_hard_blocks_from_board_adapters(self):
        _, _, controller = self.external_ram_example()
        storage = tomllib.loads(fixture_path('soc', section='external_storage', root=self.root).read_text())
        config = self.root / 'configs/adc-storage.toml'
        config.write_text(f'extends = {json.dumps(fixture_path("extended_devices", root=self.root).name)}\n'
                          f'boot_service = false\nmemory = {json.dumps(storage["memory"])}\n'
                          f'[components]\nram = {json.dumps(storage["components"]["ram"])}\n')
        path = self.root / 'adc-storage-system.toml'
        path.write_text(f'name = "adc_storage"\n[clocks]\ncpu = 80\nperipheral = 100\n'
                        f'[socs.mcu]\nmanifest = "{config}"\nclock = "cpu"\nperipheral_clock = "peripheral"\n'
                        f'[board]\nplatform = "{fixture_board()}"\n'
                        f'[board.memory]\nsoc = "mcu"\ncontroller = "{controller}"\n'
                        '[board.adc]\nresource = "jxadc"\nperipheral = "mcu.adc"\n')
        _, spec, board, _ = load_system(path)
        selected = self.build(spec, board=board)
        self.assertIn('nexys_video_adc adc_adapter(', render_board(selected, board)['source'].read_text())
        text = controller.read_text()
        self.assertEqual(text.count('[pads]'), 1)
        controller.write_text(text.replace('[pads]', 'exclusive_primitives = ["XADC"]\n[pads]'))
        shutil.rmtree(selected.generated / 'board')
        self.reject(selected, board, 'exclusive primitive')

    def test_board_rejects_simulation_and_application_provenance(self):
        self.reject(self.build(synthesis=False), self.board, 'requires SystemLayout\\(synthesis=True\\)')
        self.reject(self.build(board=None), self.board, 'requires a SystemLayout built with its board')
        selected = self.build()
        manifest = selected.generated / 'manifest.json'
        data = json.loads(manifest.read_text())
        data['socs'][0]['images'] = {'ram': {'path': 'application.hex'}}
        manifest.write_text(json.dumps(data))
        self.reject(selected, self.board, 'does not accept application images')

    def test_platform_extends_inherits_resources_and_constraint_fragments(self):
        selected = self.build(self.uart_spec())
        child = self.root / 'child'
        (child / 'pins').mkdir(parents=True)
        (child / 'pins/jd.xdc').write_text('# Child-owned fragment\n')
        parent = fixture_platform()
        (child / 'platform.toml').write_text(
            f'extends = "{parent}"\n'
            '[resources.jd]\nport = "jd"\nwidth = 8\ndirections = ["input", "output", "enable"]\n'
            'constraints = ["pins/jd.xdc"]\n')
        board = replace(self.board, pins=(Pin('uart_rx', input='rx'), Pin('jd', output='tx0', bit=2),
                                          Pin('ja', output='tx1', bit=3)))
        with patch.object(system_platform, 'platform_path', return_value=child / 'platform.toml'):
            result = render_board(selected, board)
        xdc = result['xdc'].read_text()
        self.assertEqual(xdc.count(str(child / 'pins/jd.xdc')), 1)
        for fragment in ('clock_reset', 'uart_rx', 'ja'):
            self.assertEqual(xdc.count(f'{parent.parent.name}/pins/{fragment}.xdc'), 1)
        self.assertIn('inout wire [7:0] jd', result['source'].read_text())

    def test_constraint_fragments_are_owned_present_and_used_once(self):
        selected = self.build(self.uart_spec())
        pins = (Pin('uart_rx', input='rx'), Pin('ja', output='tx0', bit=2), Pin('ja', output='tx1', bit=3))
        board = replace(self.board, pins=pins)
        platform = self.root / 'platform'
        shutil.copytree(fixture_platform().parent, platform)
        manifest = platform / 'platform.toml'
        original = manifest.read_text()
        with patch.object(system_platform, 'platform_path', return_value=manifest):
            for fragment in ('pins/missing.xdc', '../outside.xdc'):
                with self.subTest(fragment=fragment):
                    (self.root / 'outside.xdc').write_text('# Exists outside the platform\n')
                    manifest.write_text(original.replace('pins/ja.xdc', fragment))
                    self.reject(selected, board, 'Missing or external platform constraint fragment')
            manifest.write_text(original.replace('constraints = ["pins/ja.xdc"]', 'constraints = []'))
            self.reject(selected, board, 'requires a constraint fragment')
            manifest.write_text(original)
            result = render_board(selected, board)
        xdc, tcl = result['xdc'].read_text(), result['tcl'].read_text()
        for fragment in ('clock_reset', 'uart_rx', 'ja'):
            self.assertEqual(xdc.count(f'/pins/{fragment}.xdc'), 1)
        self.assertNotIn('/pins/jb.xdc', xdc)
        self.assertIn('set_false_path -to [get_ports {ja[*]}]', xdc)
        self.assertIn('constrain_mmio_cdc', tcl)
        self.assertIn('constrain_interrupt_cdc', tcl)
        self.assertIn('constrain_tile_cdc', tcl)
        self.assertIn(str(ROOT / 'scripts/vivado/interrupt_cdc.tcl'),
                      json.loads(result['manifest'].read_text())['inputs'])
        self.assertIn(str(ROOT / 'scripts/vivado/tile_cdc.tcl'),
                      json.loads(result['manifest'].read_text())['inputs'])
        self.assertNotIn('set_clock_groups', xdc)
        self.assertNotIn('_release_reg', xdc)
        self.assertNotIn('write_bitstream', tcl)
        source = result['source'].read_text()
        self.assertIn("assign ja[2] = 1'b1 ? io_tx0 : 1'bz;", source)
        self.assertIn("assign ja[0] = 1'bz;", source)

    def test_tile_clock_domain_names_each_tile_as_an_owner(self):
        left, right = self.spec.socs
        selected = self.build(replace(self.spec, socs=(left, replace(right, tile_clocks=('peripheral',)))))
        tcl = render_board(selected, self.board)['tcl'].read_text()
        domains = next(line for line in tcl.splitlines() if line.startswith('set system_clock_domains'))
        self.assertRegex(domains, r'\{cpu\} .* \{left right\} ')
        self.assertIn('right.tile0', domains)
        self.assertNotIn('left.tile0', domains)

    def test_operation_errors_and_timing_failures_reach_the_caller(self):
        selected = self.build()
        with self.assertRaisesRegex(ValueError, 'Board operation'):
            render_board(selected, self.board, stage='invalid')
        rendered = render_board(selected, self.board, stage='bitstream')
        self.assertIn('synth_design -top prism_system_fpga', rendered['synthesis_tcl'].read_text())
        self.assertNotIn('-directive', rendered['synthesis_tcl'].read_text())
        area = render_board(selected, self.board, stage='bitstream', goal='area')
        self.assertIn('-flatten_hierarchy rebuilt -directive AreaOptimized_high',
                      area['synthesis_tcl'].read_text())
        rendered = render_board(selected, self.board, stage='bitstream')
        strategy = self.root / 'strategy.tcl'
        strategy.write_text(implementation.strategy_tcl('default'))
        attempt = self.root / 'attempt'
        # Execute the generated synthesis and implementation Tcl with small
        # vendor-command stubs. A failed tool and negative timing both make
        # the attempt fail; an attempt that reaches timing analysis reports its
        # slack in timing.json. Only the bitstream script writes a bitstream.
        harness = self.root / 'harness.tcl'
        for failure in ('tool', 'timing', 'pin', 'clock', 'none'):
            stubs = r'''proc create_project {args} {TOOL_FAILURE}
proc open_checkpoint {args} {}
proc read_verilog {args} {}
proc synth_design {args} {}
proc read_xdc {args} {}
proc get_cells {args} {return {}}
proc get_ports {args} {return {pin}}
proc get_pins {args} {return {pin}}
proc get_clocks {args} {return {board_clk}}
proc get_property {property object} {
    if {$property eq "SLACK"} {return SLACK_VALUE}
    if {$property eq "PERIOD" || $property eq "REQUIREMENT"} {return 20}
    return fixed
}
proc write_checkpoint {args} {}
proc report_timing_summary {args} {}
proc report_timing {args} {}
proc report_utilization {args} {}
proc opt_design {args} {}
proc place_design {args} {}
proc phys_opt_design {args} {}
proc route_design {args} {}
proc report_route_status {args} {}
proc report_drc {args} {}
proc get_timing_paths {args} {return {path}}
proc write_bitstream {args} {puts BITSTREAM_WRITTEN}
proc set_param {args} {}
'''
            stubs = stubs.replace('TOOL_FAILURE', 'error tool_failed' if failure == 'tool' else '')
            stubs = stubs.replace('SLACK_VALUE', '-1' if failure == 'timing' else '1')
            if failure == 'pin':
                stubs = stubs.replace('return fixed', 'return {}')
            if failure == 'clock':
                stubs = stubs.replace('return {board_clk}', 'return {}')
            shutil.rmtree(attempt, ignore_errors=True)
            attempt.mkdir()
            stale_bit = attempt / 'prism_system.bit'
            stale_bit.write_bytes(b'old-artifact')
            harness.write_text(stubs + 'source {' + str(rendered['synthesis_tcl']) + '}\n')
            result = subprocess.run(['tclsh', str(harness)], capture_output=True, text=True)
            if result.returncode == 0:
                harness.write_text(stubs + f'set argv [list 2 {{{attempt}}} {{{strategy}}}]\n'
                                   'source {' + str(rendered['tcl']) + '}\n')
                result = subprocess.run(['tclsh', str(harness)], capture_output=True, text=True)
            with self.subTest(failure=failure):
                self.assertEqual(result.returncode, 0 if failure == 'none' else 1, result.stderr)
                self.assertNotIn('BITSTREAM_WRITTEN', result.stdout)
                if failure in ('timing', 'none'):
                    # The implementation script removes an earlier attempt's bitstream first.
                    self.assertFalse(stale_bit.exists())
                    timing = json.loads((attempt / 'timing.json').read_text())
                    self.assertEqual((timing['strategy'], timing['setup']),
                                     ('default', -1 if failure == 'timing' else 1))
                    # Only the timing assertion's miss writes timing_miss.txt.
                    self.assertEqual((attempt / 'timing_miss.txt').is_file(), failure == 'timing')
        # The bitstream script replaces any earlier bitstream from the routed checkpoint it is given.
        stale_bit.write_bytes(b'old-artifact')
        harness.write_text(stubs + f'set argv [list 2 {{{attempt / "post_route.dcp"}}} {{{stale_bit}}}]\n'
                           'source {' + str(rendered['bitstream_tcl']) + '}\n')
        result = subprocess.run(['tclsh', str(harness)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('BITSTREAM_WRITTEN', result.stdout)
        self.assertFalse(stale_bit.exists())


class ClockDiagnosticsTests(unittest.TestCase):
    """Check timing diagnostics using Tcl command stubs."""
    @unittest.skipUnless(shutil.which('tclsh'), 'Tcl unavailable')
    def test_diagnostics_normalize_edges_and_preserve_global_timing_gate(self):
        # The half-cycle path needs 12 ns normalized to the CPU period, while
        # the full-cycle path needs 10 ns. A global CPU->peripheral failure
        # must never be interpreted as a CPU maximum frequency.
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            for mode in ('half', 'cross', 'hold', 'missing', 'minimum', 'none'):
                stubs = r'''
proc get_property {property object} {
    switch $property {
        PERIOD {return [expr {$object eq "cpu_clk" ? 8.0 : 10.0}]}
        REQUIREMENT {return [expr {$object eq "half" ? 4.0 : ($object eq "full" ? 8.0 : 10.0)}]}
        SLACK {
            if {$::mode eq "minimum" && $object in {half full global_setup}} {return -1000.0}
            if {$::mode eq "half" && $object in {half full global_setup}} {return -2.0}
            if {$::mode eq "cross" && $object eq "global_setup"} {return -5.0}
            if {$::mode eq "hold" && $object eq "global_hold"} {return -0.1}
            return 1.0
        }
        STARTPOINT_PIN {return launch_pin}
        ENDPOINT_PIN {return capture_pin}
        STARTPOINT_CLOCK {return cpu_clk}
        ENDPOINT_CLOCK {return [expr {$::mode eq "cross" ? "peripheral_clk" : "cpu_clk"}]}
        CLASS {return pin}
    }
}
proc get_timing_paths {args} {
    if {$::mode eq "missing"} {return {}}
    if {[llength $args] == 4} {
        return [expr {"-hold" in $args ? "global_hold" : "global_setup"}]
    }
    if {"-hold" in $args} {return local_hold}
    if {"peripheral_clk" in $args} {return peripheral}
    if {"-rise_from" in $args && "-fall_to" in $args} {return half}
    if {"-rise_from" in $args && "-rise_to" in $args} {return full}
    return {}
}
'''
                harness = output / 'diagnostics.tcl'
                harness.write_text(f'set mode {mode}\n' + stubs +
                    'source {' + str(ROOT / 'scripts/vivado/system_clocks.tcl') + '}\n' +
                    'set summary [report_system_clocks {' + str(output) + '} post_route '
                    '{{cpu cpu_clk 125 {left right} 0 0} {peripheral peripheral_clk 100 {} 1 1} '
                    '{unused {} 25 {} 0 0}} 1000 8 128]\n' +
                    'if {[catch {assert_system_timing {' + str(output) + '} $summary} message]} '
                    '{puts stderr $message; exit 1}\n')
                (output / 'timing_miss.txt').unlink(missing_ok=True)
                result = subprocess.run(['tclsh', str(harness)], capture_output=True, text=True)
                with self.subTest(mode=mode):
                    self.assertEqual(result.returncode, 0 if mode == 'none' else 1, result.stderr)
                    self.assertIn('requested 125 MHz; configured 125 MHz', result.stdout)
                    self.assertIn('not verified maximum frequencies', result.stdout)
                    self.assertIn('unused domain optimized away', result.stdout)
                    if mode == 'half':
                        self.assertIn('setup estimate 83.333 MHz', result.stderr)
                        self.assertIn('retry with cpu = 76.9230769230769 in [clocks]', result.stderr)
                        self.assertIn('CPU SoCs: left right', result.stderr)
                    else:
                        self.assertNotIn('retry with', result.stdout)
                    if mode == 'minimum':
                        self.assertIn('no lower supported clock', result.stderr)
                    if mode == 'missing':
                        self.assertIn('missing setup/hold paths', result.stderr)
                    # A timing miss records its message; missing paths are not a miss.
                    missed = output / 'timing_miss.txt'
                    self.assertEqual(missed.is_file(), mode not in ('missing', 'none'))
                    if missed.is_file():
                        self.assertIn(missed.read_text().strip(), result.stderr)
                    if mode == 'hold':
                        self.assertIn('does not repair same-edge hold', result.stderr)
                    self.assertTrue((output / 'clock_timing_post_route.csv').is_file())

    @unittest.skipUnless(shutil.which('tclsh'), 'Tcl unavailable')
    def test_diagnostics_group_a_shared_clock_and_place_the_worst_setup_path(self):
        # Each mode gives the domain records, the worst setup path (slack,
        # launch clock, capture clock, class of its start) and each clock's
        # worst same-clock setup slack. pad and shared run cpu and peripheral on
        # one board_clk. The tied modes give the worst path the slack of a
        # same-clock cpu_clk path that is not the worst path. cpu_port times a
        # port against cpu_clk, so cpu_clk's own slack can be that same path.
        # controller marks the CPU domain fixed, as a memory controller clock is.
        # merged gives the CPU domain a second [clocks] name of the same rate.
        shared = '{cpu board_clk 100 {left} 0 0} {peripheral board_clk 100 {} 0 1}'
        split = '{cpu cpu_clk 125 {left} 0 0} {peripheral peripheral_clk 100 {} 0 1}'
        modes = {
            'pad': (shared, '-0.304 board_spi_0 board_clk port', 'board_clk -0.229'),
            'shared': (shared, '-0.229 board_clk board_clk pin', 'board_clk -0.229'),
            'peripheral': (split, '-1.0 peripheral_clk peripheral_clk pin', 'cpu_clk -0.5 peripheral_clk -1.0'),
            'tied_pad': (split, '-0.304 board_spi_0 peripheral_clk port', 'cpu_clk -0.304 peripheral_clk 0.5'),
            'tied_peripheral': (split, '-1.0 peripheral_clk peripheral_clk pin',
                                'cpu_clk -1.0 peripheral_clk -1.0'),
            'cpu_port': (split, '-0.304 cpu_clk cpu_clk port', 'cpu_clk -0.304 peripheral_clk 0.5'),
            'mixed': ('{cpu cpu_clk 125 {left} 0 1}', '-0.304 cpu_clk cpu_clk pin', 'cpu_clk -0.304'),
            'merged': ('{cpu cpu_clk 125 {left} 0 1 {peripheral}}', '-0.304 cpu_clk cpu_clk pin', 'cpu_clk -0.304'),
            'controller': ('{cpu cpu_clk 125 {left} 1 0}', '-0.304 cpu_clk cpu_clk pin', 'cpu_clk -0.304'),
        }
        stubs = r"""
proc get_property {property object} {
    lassign $::worst slack launch capture start
    switch $property {
        PERIOD {return [expr {$object eq "cpu_clk" ? 8.0 : 10.0}]}
        REQUIREMENT {return [expr {$object eq "cpu_clk_path" ? 8.0 : 10.0}]}
        SLACK {
            if {$object eq "global_setup"} {return $slack}
            if {[string match *_path $object]} {return [dict get $::same [string range $object 0 end-5]]}
            return 0.014
        }
        STARTPOINT_PIN {return start_pin}
        ENDPOINT_PIN {return end_pin}
        STARTPOINT_CLOCK {return $launch}
        ENDPOINT_CLOCK {return $capture}
        CLASS {return [expr {$object eq "start_pin" ? $start : "pin"}]}
    }
}
proc get_timing_paths {args} {
    if {[llength $args] == 4} {
        return [expr {"-hold" in $args ? "global_hold" : "global_setup"}]
    }
    if {"-hold" in $args} {return local_hold}
    if {"-rise_from" ni $args || "-rise_to" ni $args} {return {}}
    foreach clock [dict keys $::same] {
        if {$clock in $args} {return ${clock}_path}
    }
    return {}
}
"""
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            for mode, (records, worst, same) in modes.items():
                harness = output / 'diagnostics.tcl'
                harness.write_text(f'set worst {{{worst}}}\nset same {{{same}}}\n' + stubs +
                    'source {' + str(ROOT / 'scripts/vivado/system_clocks.tcl') + '}\n' +
                    'set summary [report_system_clocks {' + str(output) + '} post_route {' + records +
                    '} 1000 8 128]\n' +
                    'if {[catch {assert_system_timing {' + str(output) + '} $summary} message]} '
                    '{puts stderr $message; exit 1}\n')
                result = subprocess.run(['tclsh', str(harness)], capture_output=True, text=True)
                rows = [row.split(',') for row in
                        (output / 'clock_timing_post_route.csv').read_text().splitlines()[1:]]
                with self.subTest(mode=mode):
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn('Worst setup path: start_pin -> end_pin', result.stderr)
                    if mode in ('pad', 'tied_pad', 'cpu_port'):
                        self.assertNotIn('retry with', result.stdout)
                        self.assertIn('(setup -0.304 ns) starts or ends at a port; check its clocks and '
                                      'constraint', result.stdout)
                    if mode in ('peripheral', 'tied_peripheral'):
                        self.assertNotIn('retry with', result.stdout)
                        self.assertIn('stays on the peripheral clock, which no CPU SoC uses', result.stdout)
                    if mode.startswith('tied'):
                        # The CSV keeps the CPU row's retry; the text does not
                        # apply it to a path on another clock or at a port.
                        self.assertEqual(rows[0][0], 'cpu')
                        self.assertNotEqual(rows[0][6], '')
                        slack = rows[0][4]
                        self.assertIn(f'The cpu clock also has a same-clock setup path at {slack} ns.',
                                      result.stdout)
                    else:
                        self.assertNotIn('also has a same-clock setup path', result.stdout)
                    if mode == 'mixed':
                        self.assertIn('cpu (CPU SoCs: left)', result.stdout)
                        self.assertIn('; retry with cpu = 111.111111111111 in [clocks] to change the CPU and '
                                      "peripheral rate together, within the installed devices' clock limits "
                                      '(rebuild required)', result.stdout)
                        self.assertIn('(setup -0.304 ns) stays on the cpu clock.', result.stdout)
                    if mode == 'merged':
                        self.assertIn('; retry with cpu = 111.111111111111 in [clocks], and with the same rate for '
                                      'peripheral to keep one clock without a crossing (rebuild required)',
                                      result.stdout)
                    if mode == 'controller':
                        self.assertNotIn('retry with', result.stdout)
                        self.assertIn('hold slack 0.014 ns; fixed-rate domain\n', result.stdout)
                    if records != shared:
                        continue
                    # One line for both domains; the CSV keeps a row per domain.
                    self.assertEqual(result.stdout.count('share one clock'), 1)
                    self.assertIn('cpu and peripheral share one clock (CPU SoCs: left): requested 100 MHz; '
                                  'configured 100 MHz; same-clock setup estimate 97.761 MHz; '
                                  'setup slack -0.229 ns; hold slack 0.014 ns', result.stdout)
                    cpu, peripheral = rows
                    self.assertEqual((cpu[0], cpu[6], peripheral[0], peripheral[6]),
                                     ('cpu', '90.9090909090909', 'peripheral', ''))
                    self.assertEqual(cpu[1:6], peripheral[1:6])
                    self.assertEqual(cpu[4:6], ['-0.229', '0.014'])
                    if mode == 'shared':
                        self.assertIn('if the worst setup path is a cpu-domain path, retry with cpu = '
                                      '90.9090909090909 in [clocks] (rebuild required)', result.stdout)
                        self.assertIn('(setup -0.229 ns) stays on the cpu and peripheral clock.', result.stdout)
                        self.assertNotIn('starts or ends at a port', result.stdout)


if __name__ == '__main__':
    unittest.main()
