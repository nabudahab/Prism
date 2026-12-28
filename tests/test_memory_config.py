"""Check memory-map validation, installed capacities and generated artifacts.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_memory_config
"""
from copy import deepcopy
import json
import os
import re
import shutil
from pathlib import Path
import tempfile
import tomllib
import unittest

from scripts.build import manifests
from scripts.build.components import Components
from scripts.build.layout import Layout
from scripts.build.memory import dma_request_lines, generate, mmio_layout
from scripts.build.registers import copy_map
from scripts.software_target import export
from tests.soc_inputs import _toml, fixture_input, fixture_path, soc_text

ROOT = Path(__file__).resolve().parents[1]
SOC = fixture_path('scalar')


class MemoryConfigTests(unittest.TestCase):
    """Check map validation and consistent addresses across RTL and software artifacts."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='prism-memory-config-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.map = self.root / 'map.toml'
        self.values = {
            'rom_base': 0x1000, 'rom_bytes': 0x80, 'rom_reserved_bytes': 0x200,
            'ram_base': 0x20000, 'ram_bytes': 0x800, 'ram_reserved_bytes': 0x1000,
            'interrupts': {'sensor': 7, 'reserved': 18},
            'dma_requests': {'capture': 31},
            'exempt': {'sensor': {'bit': 33, 'region': 'sensor'}},
            'mmio': {
                'base': 0x8100, 'bytes': 0x400, 'peripheral_stride': 0x80,
                'regions': {
                    'sensor': {'base': 0x8180, 'bytes': 0x80, 'registers': 'registers.toml'},
                    'reserved': {'base': 0x8200, 'bytes': 0x80, 'status': 'WIP',
                                 'description': 'Reservation for a future device.'},
                },
            },
        }
        self.decoder = self.root / 'decoder.toml'
        self.decoder.write_text('''name = "fixture_decoder"
[mmio_requirements]
required_regions = ["sensor"]
slot_bytes = 128
''')
        (self.root / 'registers.toml').write_text('''name = "fixture_sensor"

[interfaces]
software = "fixture_sensor_registers_v1"

[[registers]]
name = "sample"
offset = 0
access = "ro"
''')

    def generate_layout(self, *, components=()):
        self.map.write_text(''.join(f'{key} = {_toml(value)}\n' for key, value in self.values.items()))
        generate(self.root, {'memory': self.map.name}, self.root, components=components)
        return {name: (self.root / name).read_text() for name in
                ('memory_layout.vh', 'memory.ld', 'prism_memory_map.h', 'memory-map.json')}

    def assert_symbols(self, files, symbols):
        for symbol, value in symbols.items():
            self.assertIn(f"`define PRISM_{symbol} 32'h{value:08x}\n", files['memory_layout.vh'])
            self.assertIn(f'#define PRISM_{symbol} 0x{value:08x}\n', files['prism_memory_map.h'])

    def test_fixture_map_without_supplied_regions_or_slot_size_exports(self):
        files = self.generate_layout(components=[(self.decoder, Components().load(self.decoder))])
        description = json.loads(files['memory-map.json'])
        for key in ('mmio', 'interrupts', 'dma_requests', 'exempt'):
            self.assertEqual(description[key], self.values[key])
        self.assert_symbols(files, {
            'BOOT_ROM_BASE': 0x1000, 'RAM_BASE': 0x20000, 'MMIO_BASE': 0x8100, 'PERIPHERAL_STRIDE': 128,
            'SENSOR_BASE': 0x8180, 'SENSOR_BYTES': 128, 'RESERVED_BASE': 0x8200, 'RESERVED_BYTES': 128,
            'IRQ_SENSOR_BIT': 7, 'IRQ_SENSOR_MASK': 1 << 7, 'IRQ_SENSOR_CLAIM_ID': 8,
            'DMA_REQUEST_CAPTURE': 31,
            'WATCHDOG_EXEMPT_WORDS': 2, 'WATCHDOG_EXEMPT_SENSOR': 33,
        })
        self.assertIn('ROM (rx) : ORIGIN = 0x00001000', files['memory.ld'])
        self.assertIn('RAM (rwx) : ORIGIN = 0x00020000', files['memory.ld'])
        self.assertIn('#define PRISM_WATCHDOG_EXEMPT_WORD(bit)', files['prism_memory_map.h'])
        self.assertIn('#define PRISM_SENSOR (', files['prism_memory_map.h'])
        self.assertNotIn('#define PRISM_RESERVED (', files['prism_memory_map.h'])

    def test_portable_map_preserves_supplied_reservations_and_bindings(self):
        config, _ = manifests.load_inherited(SOC, manifests.SOC, manifests.SOC_PATHS)
        original = Path(config['memory'])
        portable = self.root / 'portable'
        copied = portable / original.name
        copy_map(original, copied)
        for root, path in ((self.root, original), (portable, copied)):
            generate(root, {'memory': str(path)}, root)
        for filename, provenance_lines in (('memory_layout.vh', 2), ('memory.ld', 1), ('prism_memory_map.h', 0)):
            self.assertEqual((self.root / filename).read_text().splitlines()[provenance_lines:],
                             (portable / filename).read_text().splitlines()[provenance_lines:])
        source, target = (tomllib.loads(path.read_text()) for path in (original, copied))
        self.assertEqual(source['interrupts'], target['interrupts'])
        for name, region in source['mmio']['regions'].items():
            adapted = target['mmio']['regions'][name]
            self.assertEqual({key: value for key, value in region.items() if key != 'registers'},
                             {key: value for key, value in adapted.items() if key != 'registers'})
            if 'registers' in region:
                self.assertTrue((copied.parent / adapted['registers']).is_file())

    def test_request_and_exempt_names_cannot_replace_region_symbols(self):
        original = self.values
        for region, table, name, value in (
                ('dma_request_input', 'dma_requests', 'input_base', 1),
                ('watchdog_exempt_output', 'exempt', 'output_bytes', {'bit': 2, 'region': 'reserved'})):
            with self.subTest(region=region):
                self.values = deepcopy(original)
                self.values['mmio']['regions'][region] = {'base': 0x8280, 'bytes': 0x80}
                self.values[table][name] = value
                with self.assertRaisesRegex(ValueError, 'PRISM_' + region.upper()):
                    self.generate_layout()

    def test_register_pointer_cannot_redefine_the_memory_header_guard(self):
        self.values['mmio']['regions']['memory_map_h'] = {
            'base': 0x8280, 'bytes': 0x80, 'registers': 'registers.toml'}
        with self.assertRaisesRegex(ValueError, 'Register pointers collide'):
            self.generate_layout()

    def test_export_checks_device_names_against_the_selected_harts_and_headers(self):
        self.values['ram_bytes'] = 0x4000
        self.values['ram_reserved_bytes'] = 0x4000
        regions = self.values['mmio']['regions']
        for name in ('hart0_misa', 'hart0_march', 'hart0_has_zicsr', 'harts_h', 'irq_handlers_h', 'unchecked'):
            with self.subTest(name=name):
                regions[name] = {'base': 0x8280, 'bytes': 0x80, 'registers': 'registers.toml'}
                self.generate_layout()
                with self.assertRaisesRegex(ValueError, 'PRISM_' + name.upper()):
                    export(self.map, 'rv32i_zicsr_zifencei', self.root / 'target')
            del regions[name]
        regions['hart1_misa'] = {'base': 0x8280, 'bytes': 0x80, 'registers': 'registers.toml'}
        self.generate_layout()
        export(self.map, 'rv32i_zicsr_zifencei', self.root / 'target')
        with self.assertRaisesRegex(ValueError, 'PRISM_HART1_MISA'):
            export(self.map, 'rv32i_zicsr_zifencei', self.root / 'target', hart_count=2)

    def test_storage_errors_name_file_key_value_and_rule(self):
        for key, value, reason in (
                ('ram_bytes', 0x81, 'must be a multiple of eight'),
                ('rom_bytes', True, 'must be an integer'),
                ('rom_bytes', 0x208, 'must fit the rom_reserved_bytes=512 window'),
                ('ram_base', 0xfffffff8, 'must fit the 32-bit address space')):
            with self.subTest(key=key, value=value):
                original = self.values[key]
                self.values[key] = value
                with self.assertRaises(ValueError) as raised:
                    self.generate_layout()
                self.assertIn(f'{self.map}:', str(raised.exception))
                self.assertIn(f'{key}={value}', str(raised.exception))
                self.assertIn(reason, str(raised.exception))
                self.values[key] = original

    def test_storage_overlap_rejected(self):
        for address in (self.values['rom_base'], self.values['mmio']['base']):
            with self.subTest(address=address), self.assertRaisesRegex(ValueError, 'overlap'):
                self.values['ram_base'] = address
                self.generate_layout()

    def test_refresh_preserves_an_open_view_of_the_previous_map(self):
        before = self.generate_layout()
        path = self.root / 'memory-map.json'
        with path.open() as previous:
            self.values['rom_base'] = 0x3000
            after = self.generate_layout()
            self.assertEqual(previous.read(), before[path.name])
        self.assertNotEqual(after[path.name], before[path.name])

    def test_addresses_relocate_in_rtl_software_linker_and_description(self):
        self.values['rom_base'] = 0x3000
        self.values['mmio']['base'] = 0x9100
        for region in self.values['mmio']['regions'].values():
            region['base'] += 0x1000
        files = self.generate_layout()
        self.assert_symbols(files, {'BOOT_ROM_BASE': 0x3000, 'MMIO_BASE': 0x9100, 'SENSOR_BASE': 0x9180})
        self.assertIn('ROM (rx) : ORIGIN = 0x00003000', files['memory.ld'])
        self.assertEqual(json.loads(files['memory-map.json'])['mmio'], self.values['mmio'])

    def test_mmio_rejects_overflow_invalid_region_names_extents_and_overlaps(self):
        for name, start, length, diagnostic in (
                ('other', 0x8180, 0x80, 'overlap'),
                ('other', 0x8500, 0x80, 'Invalid MMIO reservation other'),
                ('other', 0x8300, 0, 'Invalid MMIO reservation other'),
                ('other', 0x8300, True, 'Invalid MMIO reservation other'),
                ('ram', 0x8300, 0x80, 'reserved MMIO region name'),
                ('bad-name', 0x8300, 0x80, 'reserved MMIO region name')):
            values = deepcopy(self.values)
            values['mmio']['regions'][name] = {'base': start, 'bytes': length}
            with self.subTest(name=name, start=start, length=length), self.assertRaisesRegex(ValueError, diagnostic):
                mmio_layout(values)
        self.values['mmio']['bytes'] = 1 << 32
        with self.assertRaisesRegex(ValueError, 'Invalid MMIO aperture'):
            mmio_layout(self.values)

    def test_each_selected_component_can_require_regions_and_aligned_slots(self):
        component = (self.decoder, Components().load(self.decoder))
        for field, value, diagnostic in (
                ('base', 0x8101, 'aperture'),
                ('bytes', 0x401, 'aperture'),
                ('peripheral_stride', 0x100, '128-byte MMIO peripheral_stride')):
            values = deepcopy(self.values)
            values['mmio'][field] = value
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, diagnostic):
                mmio_layout(values, components=[component])
        for field, value in (('base', 0x817f), ('bytes', 0x40)):
            values = deepcopy(self.values)
            values['mmio']['regions']['sensor'][field] = value
            mmio_layout(values)
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, 'one aligned 128-byte slot'):
                mmio_layout(values, components=[component])
        del self.values['mmio']['regions']['sensor']
        mmio_layout(self.values)
        with self.assertRaisesRegex(ValueError, 'requires MMIO reservations sensor'):
            mmio_layout(self.values, components=[component])

    def test_layout_uses_selected_assembly_and_bus_requirements(self):
        config, _ = manifests.load_inherited(SOC, manifests.SOC, manifests.SOC_PATHS)
        assembly = Path(config['assembly'])
        record = Components().load(assembly)
        values = manifests.load(config['memory'], manifests.MEMORY)
        mmio_layout(values, components=[(assembly, record)])
        for name in record['mmio_requirements']['required_regions']:
            changed = deepcopy(values)
            del changed['mmio']['regions'][name]
            with self.subTest(region=name), self.assertRaisesRegex(ValueError, 'requires MMIO reservations ' + name):
                mmio_layout(changed, components=[(assembly, record)])

        bus = self.root / 'bus.toml'
        bus.write_text(f'extends = {json.dumps(config["components"]["peripheral_bus"])}\n'
                       '[mmio_requirements]\nrequired_regions = ["fixture_required"]\n')
        soc = self.root / 'soc.toml'
        soc.write_text(f'extends = {json.dumps(str(SOC))}\n[components]\n'
                       f'peripheral_bus = {json.dumps(str(bus))}\n')
        with self.assertRaisesRegex(ValueError, 'bus.toml: requires MMIO reservations fixture_required'):
            Layout(soc, build_root=self.root / 'layout')
        self.assertFalse((self.root / 'layout/generated/memory_layout.vh').exists())

    def test_invalid_component_requirements_fail_with_the_manifest_path(self):
        for key, value in (('required_regions', 'sensor'), ('required_regions', ['sensor', 'sensor']),
                           ('required_regions', ['bad-name']), ('slot_bytes', True), ('slot_bytes', 0)):
            with self.subTest(key=key, value=value), self.assertRaisesRegex(
                    ValueError, f'decoder.toml: mmio_requirements.{key}'):
                mmio_layout(self.values, components=[(self.decoder, {'mmio_requirements': {key: value}})])

    def test_map_without_reset_source_uses_its_declared_exempt_identities(self):
        region = self.values['mmio']['regions'].pop('reserved')
        self.values['mmio']['regions']['sysctrl'] = region
        self.values['exempt']['scratch'] = {'region': 'sysctrl', 'bit': 33000}
        files = self.generate_layout()
        self.assert_symbols(files, {
            'WATCHDOG_EXEMPT_SCRATCH': 33000,
            'WATCHDOG_EXEMPT_WORDS': 33000 // 32 + 1,
        })

    def test_interrupt_and_dma_request_numbers_reject_invalid_values(self):
        for bit in (7, 32, -1, True):
            with self.subTest(irq=bit), self.assertRaisesRegex(ValueError, 'external interrupt source'):
                self.values['interrupts']['reserved'] = bit
                self.generate_layout()
        self.assertEqual(dma_request_lines({}), {})
        for table in ([], 1, True, 'capture'):
            with self.subTest(table=table), self.assertRaisesRegex(ValueError, 'dma_requests must map request names'):
                dma_request_lines({'dma_requests': table})
        for name, number in (('extra', 0), ('extra', 32), ('extra', True), ('extra', '1'),
                             ('extra', 1.0), ('extra', 31), ('bad-name', 1)):
            with self.subTest(name=name, number=number), self.assertRaisesRegex(ValueError, 'Invalid or duplicate DMA'):
                dma_request_lines({'dma_requests': {'capture': 31, name: number}})


class MemoryCapacityTests(unittest.TestCase):
    """Trace installed storage capacity into firmware size checks and generated settings."""

    def replace_size(self, text, key, size):
        updated, count = re.subn(rf'^{key} = [^\n]+', f'{key} = {size}', text, flags=re.M)
        self.assertEqual(count, 1, key)
        return updated

    @unittest.skipUnless(shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                         'RISC-V GCC unavailable')
    def test_loader_overflow_names_the_map_capacity_and_fit_rule(self):
        from scripts.firmware import build
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            memory = root / 'memory.toml'
            copy_map(fixture_input('scalar', 'memory'), memory)
            memory.write_text(self.replace_size(memory.read_text(), 'rom_bytes', 8))
            text = soc_text(fixture_path('scalar'))
            anchor = f'memory = "{fixture_input("scalar", "memory")}"'
            self.assertEqual(text.count(anchor), 1)
            config = root / 'soc.toml'
            config.write_text(text.replace(anchor, f'memory = "{memory}"'))
            selected = Layout(config, build_root=root / 'layout')
            with self.assertRaises(ValueError) as raised:
                build('loader', root / 'loader', clock_hz=100_000_000, peripheral_hz=100_000_000,
                      selected_layout=selected)
            self.assertIn(f'{memory}: rom_bytes=8:', str(raised.exception))
            self.assertIn('boot service must fit within the installed ROM', str(raised.exception))

    def test_map_sizes_reach_storage_and_software(self):
        for ram_bytes, rom_bytes in ((24576, 6144), (131072, 8192)):
            with self.subTest(ram=ram_bytes, rom=rom_bytes), tempfile.TemporaryDirectory() as directory:
                output = Path(directory)
                memory = output / 'memory.toml'
                copy_map(fixture_input('scalar', 'memory'), memory)
                text = self.replace_size(memory.read_text(), 'ram_bytes', ram_bytes)
                text = self.replace_size(text, 'rom_bytes', rom_bytes)
                memory.write_text(text)
                config = output / 'soc.toml'
                text = soc_text(fixture_path('scalar'))
                anchor = f'memory = "{fixture_input("scalar", "memory")}"'
                self.assertEqual(text.count(anchor), 1)
                config.write_text(text.replace(anchor, f'memory = "{memory}"'))
                selected = Layout(config, build_root=output / 'layout')
                self.assertEqual(selected.memory['ram_bytes'], ram_bytes)
                self.assertEqual(selected.memory['rom_bytes'], rom_bytes)
                self.assertIn(f'LENGTH = {ram_bytes}', (selected.generated / 'memory.ld').read_text())
                self.assertIn(f'LENGTH = {rom_bytes}', (selected.generated / 'memory.ld').read_text())
                header = (selected.generated / 'memory_layout.vh').read_text()
                self.assertIn(f"`define PRISM_RAM_BYTES 32'h{ram_bytes:08x}", header)
                self.assertIn(f"`define PRISM_BOOT_ROM_BYTES 32'h{rom_bytes:08x}", header)


if __name__ == '__main__':
    unittest.main()
