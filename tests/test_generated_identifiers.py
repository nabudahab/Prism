"""Check generated-scope collisions before an accepted configuration reaches lint."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from scripts.build.components import Components, rtl_identifier
from scripts.build.isolation import namespace, upstream_units
from scripts.build.layout import Layout
from scripts.build.system import Clock, SoC, System, SystemLayout
from tests.soc_inputs import fixture_path, parked_soc, soc_text

ROOT = Path(__file__).resolve().parents[1]


class GeneratedIdentifierTests(unittest.TestCase):
    """Exercise name collisions between public signals and generated design units."""

    def test_unescaped_keywords_are_not_module_tops(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'component.toml'
            for name in ('module', 'wire', 'class', 'checker', 'interconnect', 'nettype', 'endcase', 'soft'):
                with self.subTest(name=name):
                    path.write_text(f'[entrypoints.component]\ntop = "{name}"\nfiles = ["unit.sv"]\n')
                    with self.assertRaisesRegex(ValueError, 'valid module top'):
                        Components().load(path)
            for name in ('module_state', 'control', 'sensor_2'):
                self.assertTrue(rtl_identifier(name))

    def test_generated_bank_names_and_irq_names_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = soc_text(fixture_path('scalar'))
            anchor = 'gpio_out = "gpio_out"'
            self.assertEqual(source.count(anchor), 1)
            for name in ('devices', 'gpio_a', 'gpio_a_irq', 'uart_bus'):
                with self.subTest(name=name):
                    path = root / 'soc.toml'
                    path.write_text(source.replace(anchor, f'gpio_out = "{name}"'))
                    with self.assertRaisesRegex(ValueError, 'reserved SoC logical port|IRQ or DMA request signals collide'):
                        Layout(path, build_root=root / name)

    def test_instance_names_cannot_shadow_the_bank_fabric(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = soc_text(fixture_path('scalar'))
            anchor = '[peripherals.gpio_a]'
            self.assertEqual(source.count(anchor), 1)
            for name in ('module', 'devices', 'fabric'):
                with self.subTest(name=name):
                    path = root / 'soc.toml'
                    path.write_text(source.replace(anchor, f'[peripherals.{name}]'))
                    with self.assertRaisesRegex(ValueError, 'unreserved SystemVerilog identifiers'):
                        Layout(path, build_root=root / name)

    def test_instance_names_cannot_generate_a_used_bank_signal(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = soc_text(fixture_path('scalar'))
            anchor = '[peripherals.gpio_a]'
            self.assertEqual(source.count(anchor), 1)
            # gives private_clk; uart_source_n_rst twice; machine_timer_irq
            for name, collision in (('private', 'private_clk'), ('uart_source', 'uart_source_n_rst'),
                                    ('machine_timer', 'machine_timer_irq')):
                with self.subTest(name=name):
                    path = root / 'soc.toml'
                    path.write_text(source.replace(anchor, f'[peripherals.{name}]\nregion = "gpio_a"\n'
                                                           'interrupt = "gpio_a"'))
                    with self.assertRaisesRegex(ValueError, f'collide.*{collision}'):
                        Layout(path, build_root=root / name)

    def test_exported_port_cannot_be_renamed_with_a_design_unit(self):
        source = 'module control; endmodule\nmodule top(input logic control); endmodule\n'
        with self.assertRaisesRegex(ValueError, 'ports collide.*control'):
            namespace(source, 'soc_', 'top', protected={'control'})
        translated, names = namespace(source, 'soc_', 'top', protected={'status'})
        self.assertEqual(names, {'control': 'soc_control'})
        self.assertIn('module soc_control;', translated)

    def test_upstream_units_include_declarations_after_returning_from_a_header(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            outer = root / 'outer' / 'header.svh'
            inner = root / 'inner' / 'header.svh'
            marked = (f'`line 1 "{outer}" 1\npackage before_pkg; endpackage\n'
                      f'`line 1 "{inner}" 1\npackage nested_pkg; endpackage\n'
                      f'`line 3 "{outer}" 2\npackage after_pkg; endpackage\n')

            def preprocess(sources, include_dirs, *flags):
                return '' if flags else marked

            roots = ((outer.parent, {'before_pkg', 'after_pkg'}), (inner.parent, {'nested_pkg'}))
            for vendor_root, expected in roots:
                with self.subTest(vendor_root=vendor_root):
                    units = upstream_units(preprocess, 'fixture', [], [], vendor_root, [], [], '', [], ['-P'])
                    self.assertEqual(units, expected)

    def test_lifetime_qualified_units_are_renamed_by_name(self):
        source = ('package automatic shared_pkg; localparam int WIDTH = 4; endpackage\n'
                  'interface static shared_if; logic [shared_pkg::WIDTH-1:0] data; endinterface\n'
                  'module automatic counted(output logic [3:0] value); assign value = 4\'(shared_pkg::WIDTH); endmodule\n'
                  'module plain(output logic [3:0] value); assign value = 0; endmodule\n'
                  'module static top(output logic [3:0] counted_value, plain_value, bus_value);\n'
                  '    shared_if bus();\n'
                  '    assign bus.data = 1;\n'
                  '    assign bus_value = bus.data;\n'
                  '    counted lifetime_unit(.value(counted_value));\n'
                  '    plain ordinary_unit(.value(plain_value));\n'
                  'endmodule\n')
        translated, names = namespace(source, 'soc_', 'top')
        self.assertEqual(names, {'shared_pkg': 'soc_shared_pkg', 'shared_if': 'soc_shared_if',
                                 'counted': 'soc_counted', 'plain': 'soc_plain'})
        self.assertIn('module automatic soc_counted(', translated)
        self.assertIn('module static top(', translated)
        with self.assertRaisesRegex(ValueError, 'Duplicate design-unit'):
            namespace(source + 'module static counted; endmodule\n', 'soc_', 'top')
        with self.assertRaisesRegex(ValueError, 'ports collide.*counted'):
            namespace(source, 'soc_', 'top', protected={'counted'})
        verilator = os.environ.get('VERILATOR', 'verilator')
        if shutil.which(verilator):
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / 'translated.sv'
                path.write_text(translated)
                result = subprocess.run([verilator, '--lint-only', '-Wall', '-Wno-DECLFILENAME',
                                         '-Wno-MULTITOP', '--top-module', 'top', str(path)],
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_system_rejects_a_port_accepted_by_the_individual_soc(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = soc_text(fixture_path('scalar'))
            anchor = 'gpio_out = "gpio_out"'
            self.assertEqual(source.count(anchor), 1)
            path = root / 'soc.toml'
            path.write_text(source.replace(anchor, 'gpio_out = "control"'))
            Layout(path, build_root=root / 'soc')
            specification = System((SoC('dut', parked_soc(path, root), 'cpu', 'cpu'),), (Clock('cpu'),))
            with self.assertRaisesRegex(ValueError, 'ports collide.*control'):
                SystemLayout(specification, output=root / 'system')

    def test_wrapper_local_names_are_rejected_only_for_system_composition(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = soc_text(fixture_path('scalar'))
            anchor = 'gpio_out = "gpio_out"'
            self.assertEqual(source.count(anchor), 1)
            for name in ('dbg_data', 'debug_bus', 'system_i'):
                with self.subTest(name=name):
                    path = root / 'soc.toml'
                    path.write_text(source.replace(anchor, f'gpio_out = "{name}"'))
                    Layout(path, build_root=root / name)
                    specification = System((SoC('dut', parked_soc(path, root), 'cpu', 'cpu'),),
                                           (Clock('cpu'),))
                    with self.assertRaisesRegex(ValueError, 'system wrapper names.*' + name):
                        SystemLayout(specification, output=root / (name + '-system'))


if __name__ == '__main__':
    unittest.main()
