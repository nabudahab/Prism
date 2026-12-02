"""Exercise component-owned names, arbitrary metadata and consumed-field validation.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_manifest_namespaces
"""
from copy import deepcopy
from datetime import date, datetime, time
import json
from pathlib import Path
import tempfile
import tomllib
import unittest

from scripts.build.components import Components
from scripts.build.layout import Layout
from scripts.build.software import boot_service, validate_capabilities
from tests.component_inputs import ComponentFixture
from tests.soc_inputs import fixture_input, fixture_path, soc_config, soc_text

ROOT = Path(__file__).resolve().parents[1]
METADATA = '''my_feature = true
gain = 1.25
labels = ["small", "large"]
mixed = [1, false, { arbitrary = ["value"] }]
day = 2000-01-02
instant = 2000-01-02T03:04:05Z
local_instant = 2000-01-02T03:04:05
time_of_day = 03:04:05
[capabilities.geometry]
banks = 2
dimensions = [[8, 16], [32, 64]]
[[capabilities.modes]]
name = "sample"
options = { lanes = [1, 2] }
'''


class ManifestNamespaceTests(unittest.TestCase):
    """Exercise component-defined interface names and capability metadata."""

    def test_component_capabilities_preserve_every_toml_value_kind(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'component.toml'
            text = 'name = "synthetic"\n[capabilities]\n' + METADATA
            path.write_text(text)
            data = Components().load(path)
            self.assertEqual(data, tomllib.loads(text))
            self.assertIs(data['capabilities']['my_feature'], True)
            self.assertEqual(data['capabilities']['geometry']['dimensions'], [[8, 16], [32, 64]])
            self.assertEqual(data['capabilities']['modes'][0]['options'], {'lanes': [1, 2]})

    def test_capabilities_itself_must_be_a_table(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'component.toml'
            for value in ('true', '[]', '"text"'):
                with self.subTest(value=value):
                    path.write_text('capabilities = ' + value)
                    with self.assertRaisesRegex(ValueError, 'capabilities must be a table') as raised:
                        Components().load(path)
                    self.assertIn(str(path), str(raised.exception))

    def test_custom_interface_names_require_interface_ids(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'component.toml'
            path.write_text('[interfaces]\nmy_stream = "stream_v1"')
            self.assertEqual(Components().load(path)['interfaces']['my_stream'], 'stream_v1')
            for value in ('true', '[]', '""'):
                with self.subTest(value=value):
                    path.write_text('[interfaces]\nmy_stream = ' + value)
                    with self.assertRaisesRegex(ValueError, 'interfaces.my_stream.*interface ID'):
                        Components().load(path)

    def test_synthetic_peripheral_needs_only_its_manifest_and_soc_block(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'sensor.sv').write_text('''`include "mmio_if.vh"
module sensor(mmio_if.device bus, output wire sample);
    assign bus.ready = bus.valid;
    assign bus.error = 1'b0;
    assign bus.read_data = 64'b0;
    assign sample = 1'b0;
endmodule
''')
            component = root / 'component.toml'
            component.write_text('''name = "sensor"
register_bytes = 4
address_alignment = 4
files = ["sensor.sv"]
[interfaces]
mmio = "prism_mmio64_v1"
my_stream = "sample_stream_v1"
[entrypoints.peripheral]
top = "sensor"
files = ["sensor.sv"]
[ports.sample]
direction = "output"
width = 1
[capabilities]
status = { descriptive = "component-owned" }
''' + METADATA)
            config = root / 'soc.toml'
            config.write_text(soc_text(fixture_path('scalar')) + '''
[peripherals.sensor]
component = "component.toml"
region = "accelerator_0"
connections = { sample = "sensor_sample" }
''')
            selected = Layout(config, build_root=root / 'build')
            sensor = next(d for d in selected.peripherals if d['name'] == 'sensor')
            self.assertEqual(sensor['data']['capabilities'], tomllib.loads(component.read_text())['capabilities'])
            self.assertIn('output wire sensor_sample', (selected.generated / 'soc_ports.vh').read_text())
            self.assertIn(root / 'sensor.sv', selected.synthesis_sources('soc'))

    def test_core_metadata_exports_without_overriding_package_isa(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = ComponentFixture(directory)
            path = fixture.component / 'core.toml'
            with path.open('a') as stream:
                stream.write('native_extensions = ["m"]\ncompiler_march = "rv32im"\n'
                             'custom_extensions = ["xshadow"]\n' + METADATA)
            selected = fixture.layout()
            raw = Components().load(path)['capabilities']
            self.assertEqual(raw['native_extensions'], ['m'])
            hardware = selected.software_target['hardware']
            self.assertNotIn('m', hardware['native_extensions'])
            self.assertEqual(hardware['compiler_march'], 'rv32i_zicsr_zifencei')
            self.assertEqual(hardware['custom_extensions'], [])
            for key in ('my_feature', 'geometry', 'modes', 'mixed'):
                self.assertEqual(hardware[key], raw[key])
            for key in ('day', 'instant', 'local_instant', 'time_of_day'):
                self.assertIsInstance(raw[key], (date, datetime, time))
                self.assertEqual(hardware[key], raw[key].isoformat())
            self.assertEqual(json.loads((selected.generated / 'software-target.json').read_text())['hardware'], hardware)

    def test_core_consumed_capability_fields_have_checked_types(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = ComponentFixture(directory)
            selected = fixture.layout()
            for key, value in (
                ('status', {}), ('xlen', 32.0), ('compiler_march', 32),
                ('compiler_abi', []), ('mmio', True), ('native_extensions', [{}]),
                ('custom_extensions', {}), ('evidence', [1]), ('limitations', "none"),
                ('privilege_modes', "m"), ('interrupt_inputs', [False]),
                ('validated_execution_contracts', "prism_ram_upload_v1"),
                ('instruction_access_faults', 1), ('data_access_faults', "true"),
                ('benchmark_counters', "true"),
            ):
                with self.subTest(key=key):
                    capabilities = deepcopy(selected.core['capabilities'])
                    capabilities[key] = value
                    with self.assertRaises(ValueError) as raised:
                        validate_capabilities(capabilities, selected.core_root, manifest=selected.core_path)
                    self.assertIn(str(selected.core_path), str(raised.exception))
                    self.assertIn('capabilities.' + key, str(raised.exception))

    def test_service_interface_names_are_matched_to_the_assembly(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            selected = Layout(soc_config('cacheless'), build_root=root / 'build')
            source = ROOT / 'boot/service.toml'
            text = source.read_text()
            data = tomllib.loads(text)
            references = [data[key] for key in ('startup', 'source', 'linker', 'runtime')]
            references += data['sources'] + data['headers']
            for reference in set(references):
                anchor = json.dumps(reference)
                self.assertIn(anchor, text)
                text = text.replace(anchor, json.dumps(str((source.parent / reference).resolve())))
            path = root / 'service.toml'
            table = '[required_interfaces]\n'
            self.assertEqual(text.count(table), 1)
            path.write_text(text.replace(table, table + 'custom_restart = "restart_v1"\n'))
            with self.assertRaisesRegex(ValueError, 'requires interface custom_restart=restart_v1'):
                boot_service(selected, path)
            selected.assembly['interfaces']['custom_restart'] = 'restart_v1'
            self.assertEqual(boot_service(selected, path)['required_interfaces']['custom_restart'], 'restart_v1')
            path.write_text(text.replace(table, table + 'custom_restart = 1\n'))
            with self.assertRaisesRegex(ValueError, 'required_interfaces.custom_restart.*interface ID'):
                boot_service(selected, path)
            selected.core['capabilities']['validated_execution_contracts'] = 'prism_ram_upload_v1'
            with self.assertRaisesRegex(ValueError, 'capabilities.validated_execution_contracts.*list'):
                boot_service(selected)

    def test_synthesis_component_path_is_owned_by_the_assembly(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            wrapper = root / 'wrapper.toml'
            source = root / 'alternate_top.sv'
            source.write_text('module alternate_top; endmodule\n')
            wrapper.write_text('name = "alternate_wrappers"\n' +
                               ''.join(f'\n[entrypoints.{scope}]\ntop = "{source.stem}"\n'
                                       f'files = ["{source.name}"]\n' for scope in ('tile', 'cpu', 'soc')))
            assembly = root / 'fixture_assembly.toml'
            parent = fixture_input('scalar', 'assembly')
            assembly.write_text(f'extends = {json.dumps(str(parent))}\nsynthesis_component = "{wrapper.name}"\n')
            manifest = root / 'fixture.toml'
            manifest.write_text(f'extends = {json.dumps(str(fixture_path("scalar")))}\n'
                                f'assembly = "{assembly.name}"\n')
            selected = Layout(manifest, build_root=root / 'build')
            self.assertEqual(selected.wrapper_path, wrapper)
            for scope in ('tile', 'cpu', 'soc'):
                self.assertEqual(selected.synthesis_top(scope), source.stem)
                self.assertIn(source, selected.synthesis_sources(scope))
                self.assertNotIn(source, selected.synthesis_sources(scope, wrapper=False))

    def test_soc_component_names_are_owned_by_the_assembly(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = fixture_input('scalar', 'assembly')
            text = source.read_text()
            data = tomllib.loads(text)
            for reference in set(data['dependencies'] + data['files'] + [data['synthesis_component']]):
                anchor = json.dumps(reference)
                self.assertIn(anchor, text)
                text = text.replace(anchor, json.dumps(str((source.parent / reference).resolve())))
            assembly = root / 'assembly.toml'
            assembly.write_text(text + '''
[component_slots.monitor]
entrypoint = "monitor"
interface_key = "observability"
interface = "monitor_v1"
define = "PRISM_MONITOR_MODULE"
''')
            (root / 'monitor.sv').write_text('module monitor; endmodule\n')
            (root / 'monitor.toml').write_text('''name = "monitor"
[interfaces]
observability = "monitor_v1"
[entrypoints.monitor]
top = "monitor"
files = ["monitor.sv"]
''')
            text = soc_text(fixture_path('scalar'))
            anchor = json.dumps(str(source))
            self.assertEqual(text.count(anchor), 1)
            text = text.replace(anchor, json.dumps(str(assembly)))
            self.assertEqual(text.count('[components]'), 1)
            text = text.replace('[components]', '[components]\nmonitor = "monitor.toml"')
            config = root / 'soc.toml'
            config.write_text(text)
            selected = Layout(config, build_root=root / 'build')
            self.assertIn('`define PRISM_MONITOR_MODULE monitor', (selected.generated / 'tile_selection.vh').read_text())
            self.assertIn(root / 'monitor.sv', selected.synthesis_sources('soc'))
            anchor = 'monitor = "monitor.toml"'
            self.assertEqual(text.count(anchor), 1)
            config.write_text(text.replace(anchor, 'monitor = 1'))
            with self.assertRaisesRegex(ValueError, 'components.monitor.*manifest path'):
                Layout(config, build_root=root / 'invalid')
            config.write_text(text.replace(anchor, 'unbound = "monitor.toml"'))
            with self.assertRaisesRegex(ValueError, 'components must select exactly:.*monitor'):
                Layout(config, build_root=root / 'unbound')


if __name__ == '__main__':
    unittest.main()
