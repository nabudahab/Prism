"""Check external storage selection, capacity, clock ownership and reset wiring."""
from dataclasses import replace
import json
from pathlib import Path
import tempfile
import unittest

from types import SimpleNamespace

from scripts.build import bench_cases, manifests
from scripts.build.layout import Layout
from scripts.build.system import load_system
from scripts.build.system_platform import ClockSource, MemoryBinding, clock_resources, memory_controller
from scripts.build.platforms import load_platform, platform_path
from tests.soc_inputs import fixture_path


class ExternalMemoryTests(unittest.TestCase):
    def setUp(self):
        _, spec, board, _ = load_system(fixture_path('board'))
        soc = spec.socs[0]
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.target = Layout(fixture_path('soc', section='external_storage'), build_root=root / 'layout')
        self.layout = SimpleNamespace(layouts={soc.name: self.target}, instances={soc.name: soc})
        self.platform = load_platform(platform_path(board.platform))[0]
        self.clock = clock_resources(self.platform)
        controller = root / 'controller.toml'
        (root / 'pins.xdc').touch()
        controller.write_text(f'''part = "{self.platform['part']}"
[interfaces]
memory = "{self.target.soc_components['ram'][2]['interfaces']['memory']}"
[entrypoints.adapter]
top = "probe_controller"
files = ["probe_controller.sv"]
[memory_controller]
input_hz = {self.clock['input_hz']}
user_hz = 80000000
capacity_bytes = {self.target.memory['ram_bytes']}
constraints = ["pins.xdc"]
[pads]
data_pad = {{ direction = "inout", width = 16 }}
''')
        self.controller = controller
        self.board = replace(board, memory=MemoryBinding(soc.name, str(controller)),
                             clocks=(ClockSource(soc.clock, 80),))

    def validate(self, board):
        return memory_controller(self.layout, board, self.platform, self.clock)

    def test_selection_capacity_and_map_inheritance(self):
        _, controller = self.validate(self.board)
        self.assertEqual(controller['memory_controller']['capacity_bytes'], self.target.memory['ram_bytes'])
        values, files = manifests.memory_map(self.target.memory_path)
        self.assertTrue(set(files) <= set(self.target.manifests))
        for region in values['mmio']['regions'].values():
            if 'registers' in region:
                self.assertTrue(Path(region['registers']).is_file())

    def test_only_cases_with_a_storage_model_run_on_external_memory(self):
        cases = ({'name': 'first', 'case': 'model'}, {'name': 'second', 'case': 'debug'})
        bench = SimpleNamespace(cases=cases, case_name=None,
                                runner={'external_memory_cases': ['model']})
        self.assertEqual(bench_cases.available(bench, self.target), [cases[0]])
        self.target.external_memory = False
        self.assertEqual(bench_cases.available(bench, self.target), list(cases))

    def test_reject_missing_binding_wrong_clock_and_aliasing(self):
        with self.assertRaisesRegex(ValueError, 'requires a board.memory'):
            self.validate(replace(self.board, memory=None))
        with self.assertRaisesRegex(ValueError, 'clock mismatch'):
            self.validate(replace(self.board, clocks=tuple(replace(clock, mhz=clock.mhz + 1)
                                                         for clock in self.board.clocks)))
        self.target.memory['ram_bytes'] += 8
        with self.assertRaisesRegex(ValueError, 'exceeds controller capacity'):
            self.validate(self.board)

    def test_reject_controller_part_interface_rates_pads_constraints_and_unbound_soc(self):
        original = self.controller.read_text()
        pad = 'data_pad = { direction = "inout", width = 16 }'
        edits = (
            (f'part = "{self.platform["part"]}"', 'part = "xc7a35ticsg324-1L"', 'part or memory interface mismatch'),
            ('memory = "prism_external_ram64_v1"', 'memory = "prism_rom64_v2"', 'part or memory interface mismatch'),
            ('user_hz = 80000000', 'user_hz = 0', 'positive clock rates and capacity'),
            (pad, pad.replace('inout', 'sideways'), 'invalid controller pad declarations'),
            (pad, pad.replace('16', '0'), 'invalid controller pad declarations'),
            (pad, '', 'invalid controller pad declarations'),
            ('constraints = ["pins.xdc"]', 'constraints = ["missing.xdc"]', 'requires pad constraints'),
            ('constraints = ["pins.xdc"]', 'constraints = []', 'requires pad constraints'),
            ('constraints = ["pins.xdc"]', 'constraints = "pins.xdc"', 'constraints must be an array'),
            ('constraints = ["pins.xdc"]', 'constraints = ["pins.xdc"]\ninit_files = "calibration.mem"',
             'init_files must be an array'),
            ('constraints = ["pins.xdc"]', 'constraints = ["pins.xdc"]\nexclusive_primitives = "XADC"',
             'exclusive_primitives must be an array'),
        )
        for anchor, replacement, message in edits:
            self.assertEqual(original.count(anchor), 1, anchor)
            self.controller.write_text(original.replace(anchor, replacement))
            with self.subTest(replacement=replacement), self.assertRaisesRegex(ValueError, message):
                self.validate(self.board)
        self.controller.write_text(original)
        with self.assertRaisesRegex(ValueError, 'must bind the SoC with the external RAM port'):
            self.validate(replace(self.board, memory=replace(self.board.memory, soc='other')))

    def test_generated_ip_needs_no_constraints_and_fractional_user_clocks_match(self):
        original = self.controller.read_text()
        (self.controller.parent / 'ip.tcl').touch()
        for anchor in ('constraints = ["pins.xdc"]', 'user_hz = 80000000'):
            self.assertEqual(original.count(anchor), 1, anchor)
        self.controller.write_text(original.replace('constraints = ["pins.xdc"]', 'generate_ip = "ip.tcl"')
                                   .replace('user_hz = 80000000', 'user_hz = 66666667'))
        # 66.666667 * 1000000 is 66666667.00000001 in binary floating point.
        clocks = (ClockSource(self.board.clocks[0].domain, 66.666667),)
        _, controller = self.validate(replace(self.board, clocks=clocks))
        self.assertEqual(controller['memory_controller']['user_hz'], 66666667)

    def test_reject_ram_ports_outside_the_contract_and_instances_that_shadow_them(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            parent = json.dumps(str(fixture_path('soc', section='external_storage')))
            ram, gpio = (json.dumps(str(self.target.soc_components['ram'][0])),
                         json.dumps(str(self.target.config_root / self.target.config['peripherals']['gpio_a']['component'])))
            (root / 'ram.toml').write_text(f'extends = {ram}\n[ports.mem_error]\nwidth = 2\n')
            soc = root / 'soc.toml'
            soc.write_text(f'extends = {parent}\n[components]\nram = "ram.toml"\n')
            with self.assertRaisesRegex(ValueError, r'requires exactly these \[ports\]'):
                Layout(soc, build_root=root / 'ports')
            # Instance mem generates mem_n_rst; instance mem_valid is itself a port name.
            for name in ('mem', 'mem_valid'):
                with self.subTest(name=name):
                    soc.write_text(f'extends = {parent}\n[peripherals.{name}]\ncomponent = {gpio}\n'
                                   'region = "gpio_a"\n'
                                   'connections = { gpio_in = "spare_in", gpio_out = "spare_out", gpio_oe = "spare_oe" }\n')
                    with self.assertRaisesRegex(ValueError, 'collide with external memory ports: mem_'):
                        Layout(soc, build_root=root / name)
