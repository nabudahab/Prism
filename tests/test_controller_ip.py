"""Check source accounting for platform controller IP generation."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from scripts.build.system_platform import controller_ip_inputs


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
