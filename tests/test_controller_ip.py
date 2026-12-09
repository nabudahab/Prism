"""Check source accounting for platform controller IP generation."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from scripts.build.system_platform import ControllerClock, clock_uncertainty, controller_ip_inputs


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
