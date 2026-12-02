"""Check component-owned fabric settings in inherited and standalone builds."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

from tests.soc_inputs import fixture_path
from scripts.build import artifacts, component_tests, fabric
from scripts.build.components import Components
from scripts.build.layout import Layout

ROOT = Path(__file__).resolve().parents[1]


class FabricConfigurationTests(unittest.TestCase):
    """Exercise fabric setting domains, defaults and generated literals."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='prism-fabric-config-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.parent = self.root / 'parent/fabric.toml'
        self.parent.parent.mkdir()
        self.parent.write_text('''name = "fixture_fabric"
max_tiles = 1
verification = "checks.toml"
include_dirs = ["."]
files = ["fixture_fabric.sv"]

[interfaces]
cache = "prism_cache_fabric_v1"
memory = "prism_blocking_memory_v2"

[entrypoints.fabric]
top = "fixture_fabric"
files = ["fixture_fabric.sv"]

[microarchitecture_options.ARBITRATION]
values = ["EARLIEST", "LATEST"]
default = "EARLIEST"

[microarchitecture_options.CAPTURE]
type = "boolean"
default = false

[microarchitecture_options.OPTIONAL_STAGE]
type = "boolean"
''')
        self.source = self.parent.parent / 'fixture_fabric.sv'
        self.source.write_text('''`include "fabric_config.vh"
module fixture_fabric;
    typedef enum logic {EARLIEST, LATEST} arbitration_t;
    localparam arbitration_t POLICY = `PRISM_FABRIC_ARBITRATION;
    localparam bit REGISTERED = `PRISM_FABRIC_CAPTURE;
endmodule
''')
        (self.parent.parent / 'checks.toml').write_text('stateless_controller = false\n')
        self.variant = self.root / 'fabric.toml'

    def override(self, settings):
        self.variant.write_text('extends = "parent/fabric.toml"\n[microarchitecture]\n' + settings)
        return self.variant

    def test_default_enum_and_boolean_literals_and_omitted_optional_setting(self):
        record = Components().load(self.parent)
        self.assertEqual(fabric.configuration(record, self.parent),
                         "`ifndef PRISM_FABRIC_CONFIG_VH\n`define PRISM_FABRIC_CONFIG_VH\n"
                         "`define PRISM_FABRIC_ARBITRATION EARLIEST\n"
                         "`define PRISM_FABRIC_CAPTURE 1'b0\n`endif\n")

    def test_inherited_settings_reach_layout_and_standalone_compilation(self):
        variant = self.override('ARBITRATION = "LATEST"\nCAPTURE = true\n')
        soc = self.root / 'soc.toml'
        soc.write_text(f'extends = "{fixture_path("scalar")}"\nfabric = "{variant}"\n')
        selected = Layout(soc, build_root=self.root / 'layout')
        for scope in ('cpu', 'soc'):
            self.assertIn(self.source, selected.synthesis_sources(scope))
        for manifest in (self.parent, variant):
            self.assertIn(manifest, selected.manifests)
        self.assertEqual(selected.include_dirs[0], selected.generated)

        bench = self.root / 'fixture_tb.sv'
        bench.write_text('module fixture_tb; fixture_fabric dut(); endmodule\n')
        with patch.object(artifacts, 'compile_model') as compiler:
            component_tests.compile_bench(variant, bench, self.root / 'model')
        generated = self.root / 'model/generated'
        self.assertIn(str(self.source), compiler.call_args.args[0])
        self.assertIn('-I' + str(generated), compiler.call_args.args[0])
        self.assertIn(self.parent, compiler.call_args.kwargs['inputs'])
        for directory in (selected.generated, generated):
            header = (directory / 'fabric_config.vh').read_text()
            self.assertIn('`define PRISM_FABRIC_ARBITRATION LATEST\n', header)
            self.assertIn("`define PRISM_FABRIC_CAPTURE 1'b1\n", header)

    def test_invalid_inherited_settings_fail_component_loading(self):
        for setting, diagnostic in (
                ('ARBITRATION = "latest"', 'ARBITRATION must be EARLIEST or LATEST'),
                ('ARBITRATION = ["EARLIEST"]', 'ARBITRATION must be EARLIEST or LATEST'),
                ('CAPTURE = 1', 'CAPTURE must be a boolean'),
                ('CAPTURE = "true"', 'CAPTURE must be a boolean'),
                ('CAPTUR = false', 'unknown microarchitecture.CAPTUR.*ARBITRATION, CAPTURE, OPTIONAL_STAGE')):
            with self.subTest(setting=setting), self.assertRaisesRegex(ValueError, diagnostic):
                Components().load(self.override(setting + '\n'))

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_fixture_rtl_consumes_the_generated_identifiers_and_bits(self):
        variant = self.override('ARBITRATION = "LATEST"\nCAPTURE = true\n')
        record = Components().load(variant)
        (self.root / 'fabric_config.vh').write_text(fabric.configuration(record, variant))
        xml = self.root / 'fabric.xml'
        result = subprocess.run(['verilator', '--xml-only', '--xml-output', str(xml),
                                 '-I' + str(self.root), str(self.source)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        module = ET.parse(xml).find('./netlist/module')
        self.assertEqual(module.find("./var[@name='POLICY']/const").get('name'), "1'h1")
        self.assertEqual(module.find("./var[@name='REGISTERED']/const").get('name'), "1'h1")

    def test_component_without_options_rejects_requested_setting(self):
        text = self.parent.read_text().split('[microarchitecture_options.', 1)[0]
        self.parent.write_text(text)
        with self.assertRaisesRegex(ValueError, r'unknown microarchitecture.CAPTURE.*\(none\)'):
            Components().load(self.override('CAPTURE = false\n'))

    def test_bad_option_domains_and_defaults_fail_even_without_requested_values(self):
        for table, diagnostic in (
                ('[microarchitecture_options.EXTRA]\n', 'must declare exactly one'),
                ('[microarchitecture_options.EXTRA]\ntype = "integer"\n', 'must declare exactly one'),
                ('[microarchitecture_options.EXTRA]\ntype = "boolean"\nrange = [0, 1]\n', 'must declare exactly one'),
                ('[microarchitecture_options.EXTRA]\nvalues = ["invalid-token"]\n', 'unique SystemVerilog identifiers'),
                ('[microarchitecture_options.EXTRA]\nvalues = ["FIRST", "FIRST"]\n', 'unique SystemVerilog identifiers'),
                ('[microarchitecture_options.EXTRA]\ntype = "boolean"\ndefault = 0\n', 'EXTRA.default must be a boolean'),
                ('[microarchitecture_options."bad-name"]\ntype = "boolean"\n', 'unreserved SystemVerilog identifier'),
                ('[microarchitecture_options.CONFIG_VH]\ntype = "boolean"\n', 'unreserved SystemVerilog identifier')):
            self.variant.write_text('extends = "parent/fabric.toml"\n' + table)
            with self.subTest(table=table), self.assertRaisesRegex(ValueError, diagnostic):
                Components().load(self.variant)

    def test_component_inheritance_anchors_test_paths_and_checks_child_keys(self):
        parent = self.root / 'parent/component.toml'
        parent.write_text('name = "parent"\nexamples = ["main.c"]\n[[test_runners]]\nscript = "check.py"\n'
                          '[system_clock]\nconstraints = ["clock.xdc"]\n'
                          '[resources.pad]\nconstraints = ["pad.xdc"]\n')
        child = self.root / 'child.toml'
        child.write_text('extends = "parent/component.toml"\nname = "child"\n')
        record = Components().load(child)
        self.assertEqual(record['test_runners'][0]['script'], str(parent.parent / 'check.py'))
        self.assertEqual(record['examples'], [str(parent.parent / 'main.c')])
        self.assertEqual(record['system_clock']['constraints'], [str(parent.parent / 'clock.xdc')])
        self.assertEqual(record['resources']['pad']['constraints'], [str(parent.parent / 'pad.xdc')])
        child.write_text('extends = "parent/component.toml"\nmisspelled = true\n')
        with self.assertRaisesRegex(ValueError, r'child.toml: unknown key .*misspelled'):
            Components().load(child)


if __name__ == '__main__':
    unittest.main()
