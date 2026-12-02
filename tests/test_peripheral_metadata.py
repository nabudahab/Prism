"""Check that bench-visible peripheral facts describe installed ranges and gates.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_peripheral_metadata
"""
import json
from pathlib import Path
import shutil
import re
import tempfile
import tomllib
import unittest

from tests.soc_inputs import fixture_path
from scripts.build import manifests
from scripts.build.layout import Layout


@unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
class PeripheralMetadataTests(unittest.TestCase):
    """Check generated SoC device facts with relocated, gated and absent devices."""

    def test_installed_offset_and_serial_gating_and_empty_soc(self):
        with tempfile.TemporaryDirectory(prefix='prism-peripheral-metadata-') as temporary:
            root = Path(temporary)
            parent = fixture_path('scalar')
            config, _ = manifests.load_inherited(parent, manifests.SOC, manifests.SOC_PATHS, ('peripherals',))
            memory = tomllib.loads(Path(config['memory']).read_text())
            base_devices = config['peripherals']
            choice = next(name for name, binding in base_devices.items()
                          if not tomllib.loads(Path(binding['component']).read_text()).get('serial_enable', False))
            for empty in (False, True):
                with self.subTest(empty=empty):
                    work = root / ('empty' if empty else 'installed')
                    work.mkdir()
                    manifest = work / 'soc.toml'
                    source = f'extends = {json.dumps(str(parent))}\nboot_service = false\n'
                    installed = {}
                    if empty:
                        source += '[peripherals]\n' + ''.join(f'{name} = false\n' for name in base_devices)
                    else:
                        installed = base_devices
                        component = work / 'fixture_gate.toml'
                        component.write_text(f'extends = {json.dumps(base_devices[choice]["component"])}\n'
                                             'serial_enable = true\n')
                        source += f'[peripherals.{choice}]\ncomponent = "fixture_gate.toml"\noffset = 64\n'
                    manifest.write_text(source)
                    layout = Layout(manifest, build_root=work / 'build')
                    metadata = (layout.generated / 'soc_peripheral_layout.vh').read_text()
                    self.assertRegex(metadata, rf'PERIPHERAL_COUNT = {len(installed)};')
                    if empty:
                        continue

                    def packed_values(name):
                        match = re.search(rf'{name} = \{{(.*?)\}};', metadata)
                        self.assertIsNotNone(match, name)
                        values = []
                        for literal in match[1].split(', '):
                            width, radix, digits = re.fullmatch(r"(\d+)'([hdb])([0-9a-f]+)", literal).groups()
                            value = int(digits, {'h': 16, 'd': 10, 'b': 2}[radix])
                            self.assertLess(value, 1 << int(width), literal)
                            values.append(value)
                        return list(reversed(values))

                    bases = packed_values('PERIPHERAL_BASES')
                    sizes = packed_values('PERIPHERAL_BYTES')
                    abis = packed_values('PERIPHERAL_ABIS')
                    gates = packed_values('PERIPHERAL_SERIAL_GATED')
                    self.assertEqual(len(bases), len(installed))
                    for index, (name, binding) in enumerate(installed.items()):
                        data = tomllib.loads(Path(binding['component']).read_text())
                        offset = 64 if name == choice else binding.get('offset', 0)
                        gated = name == choice or data.get('serial_enable', False)
                        region = memory['mmio']['regions'][binding.get('region', name)]
                        self.assertEqual(bases[index], region['base'] + offset)
                        self.assertEqual(sizes[index], data['register_bytes'])
                        self.assertEqual(abis[index], int.from_bytes(data['interfaces']['software'].encode(), 'big'))
                        self.assertEqual(gates[index], int(gated))



if __name__ == '__main__':
    unittest.main()
