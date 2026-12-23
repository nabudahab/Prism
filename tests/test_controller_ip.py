"""Check source accounting for platform controller IP generation."""
from pathlib import Path
import re
from tempfile import TemporaryDirectory
import tomllib
import unittest

from scripts.build.system_platform import ControllerClock, clock_uncertainty, controller_ip_inputs


PLATFORMS = Path(__file__).resolve().parents[1] / 'source/platform'


class VendorFileTests(unittest.TestCase):
    """Compare the facts that vendor tools need in their own files with the controller manifests."""

    def controllers(self, pattern):
        found = [(path, tomllib.loads((path.parent / 'component.toml').read_text()))
                 for path in sorted(PLATFORMS.glob(f'*/*/{pattern}'))]
        self.assertTrue(found)
        return found

    def test_controller_project_matches_its_manifest(self):
        for path, component in self.controllers('*.prj'):
            with self.subTest(project=path.name):
                values = dict(re.findall(r'<(\w+)>([^<]*)</\1>', path.read_text()))
                controller = component['memory_controller']
                self.assertEqual(re.sub(r'[-/]', '', values['TargetFPGA']), component['part'].replace('-', ''))
                self.assertEqual(int(values['C0_MEM_SIZE']), controller['capacity_bytes'])
                # The user clock is the DDR clock divided by the PHY ratio.
                ratio = int(values['PHYRatio'].split(':')[0])
                self.assertEqual(round(1e12 / int(values['TimePeriod']) / ratio), controller['user_hz'])
                self.assertEqual(int(values['DataWidth']), component['pads']['ddr3_dq']['width'])

    def test_controller_core_options_match_its_manifest(self):
        for path, component in self.controllers('core.yml'):
            with self.subTest(core=path.name):
                values = dict(re.findall(r'^(\w+): *(\S+)$', path.read_text(), re.M))
                controller = component['memory_controller']
                self.assertEqual(float(values['input_clk_freq']), controller['input_hz'])
                self.assertEqual(float(values['sys_clk_freq']), controller['user_hz'])
                self.assertTrue(component['part'].endswith(values['speedgrade']))
                self.assertEqual(8 * int(values['sdram_module_nb']), component['pads']['ddram_dq']['width'])


class ControllerIPTests(unittest.TestCase):
    def test_controller_inputs_are_relative_and_required(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            component = root / 'component.toml'
            script = root / 'generate.tcl'
            preset = root / 'preset.xml'
            component.write_text('[memory_controller]\ngenerate_ip="generate.tcl"\nip_inputs=["preset.xml"]\n')
            script.touch()
            with self.assertRaisesRegex(ValueError, 'missing IP generation input'):
                controller_ip_inputs(component)
            preset.touch()
            self.assertEqual(controller_ip_inputs(component), [script, preset])
            child = root / 'variant' / 'component.toml'
            child.parent.mkdir()
            child.write_text('extends="../component.toml"\n')
            self.assertEqual(controller_ip_inputs(child), [script, preset])
            component.write_text('[memory_controller]\nip_inputs=["preset.xml"]\n')
            with self.assertRaisesRegex(ValueError, 'requires a generate_ip'):
                controller_ip_inputs(component)
            component.write_text('[memory_controller]\n')
            self.assertEqual(controller_ip_inputs(component), [])

    def test_platform_margin_covers_user_clocks_and_forwarded_clocks(self):
        clock = {'input_port': 'osc', 'uncertainty_ns': '0.200'}
        bindings = {'device': 20, 'oscillator': None}
        self.assertEqual(clock_uncertainty(clock, bindings, 1), ['set_clock_uncertainty 0.200 [get_clocks *]'])
        bindings['processor'] = ControllerClock(80000000)
        constraints = clock_uncertainty(clock, bindings, 1)
        self.assertEqual(constraints, [
            'set_clock_uncertainty 0.200 [get_clocks -of_objects [get_ports osc]]',
            'set_clock_uncertainty 0.200 [get_clocks -of_objects [get_pins {clock_buffer_device/O}]]',
            'set_clock_uncertainty 0.200 [get_clocks -of_objects [get_nets {domain_processor_clk}]]',
            'set_clock_uncertainty 0.200 [get_clocks board_spi_0]',
        ])
