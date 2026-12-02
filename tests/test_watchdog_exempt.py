"""Check map identities, sparse register arrays and generated reset wiring."""
import copy
import json
from pathlib import Path
import tempfile
import tomllib
import unittest

from scripts.build import memory, registers
from scripts.build.layout import Layout
from tests.soc_inputs import _toml, fixture_input, fixture_path, soc_text

ROOT = Path(__file__).resolve().parents[1]


class WatchdogExemptTests(unittest.TestCase):
    """Check generated reset exemption identities, bounds and reserved symbols."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='prism-watchdog-exempt-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.map = self.root / 'memory.toml'
        registers.copy_map(fixture_input('scalar', 'memory'), self.map)
        self.original = self.map.read_text()
        self.values = tomllib.loads(self.original)
        descriptions = [self.map.parent / region['registers']
                        for region in self.values['mmio']['regions'].values() if 'registers' in region]
        self.component, self.watchdog = next((path, data) for path in descriptions
                                             if 'exemptions' in (data := tomllib.loads(path.read_text())))
        self.rules = self.watchdog['exemptions']

    def generate(self):
        memory.generate(self.root, {'memory': str(self.map)}, self.root)
        return (self.root / 'prism_memory_map.h').read_text()

    def select(self, extra=''):
        config = self.root / 'soc.toml'
        source = soc_text(fixture_path('scalar'))
        anchor = json.dumps(str(fixture_input('scalar', 'memory')))
        self.assertEqual(source.count(anchor), 1)
        config.write_text(source.replace(anchor, json.dumps(str(self.map))) + f'''
[peripherals.watchdog]
component = "{fixture_input("extended_devices", "peripherals", "watchdog", "component")}"
region = "watchdog"
interrupt = "watchdog"
connections = {{ reset_request = "watchdog_reset_request" }}
''' + extra)
        return Layout(config, build_root=self.root / 'layout')

    def test_map_identities_are_exported(self):
        header = self.generate()
        for name, block in self.values['exempt'].items():
            self.assertIn(f"#define PRISM_WATCHDOG_EXEMPT_{name.upper()} 0x{block['bit']:08x}", header)
        words = max(block['bit'] for block in self.values['exempt'].values()) // 32 + 1
        self.assertIn(f'uint32_t exempt[{words}]', header)
        self.assertIn(f"PRISM_WATCHDOG_EXEMPT0_OFFSET 0x{4 * self.rules['prefix_words']:08x}", header)

    def test_map_uses_its_component_exemption_rules(self):
        region = next(block['region'] for block in self.values['exempt'].values())
        rules = dict(self.rules, ineligible_regions=[region])
        original = self.component.read_text()
        anchor = 'ineligible_regions = ' + _toml(self.rules['ineligible_regions'])
        self.assertEqual(original.count(anchor), 1)
        self.component.write_text(original.replace(anchor, 'ineligible_regions = ' + _toml(rules['ineligible_regions'])))
        with self.assertRaisesRegex(ValueError, 'eligible MMIO block'):
            self.generate()

    def test_selected_reset_source_owns_exemption_capacity(self):
        component = self.root / 'supervisor.toml'
        component.write_text(f'extends = {json.dumps(str(fixture_input("extended_devices", "peripherals", "watchdog", "component")))}\n'
                             '[exemptions]\nreservation_bytes = 36\n')
        config = self.root / 'soc.toml'
        config.write_text(f'extends = {json.dumps(str(fixture_path("scalar")))}\n'
                          '[peripherals.supervisor]\ncomponent = "supervisor.toml"\nregion = "watchdog"\n'
                          'connections = { reset_request = "supervisor_reset" }\n')
        with self.assertRaisesRegex(ValueError, 'supervisor.toml: Exempt array exceeds'):
            Layout(config, build_root=self.root / 'small-supervisor')

    def test_empty_table_still_has_one_word(self):
        self.values['exempt'] = {}
        self.assertEqual(memory.exempt_words(self.values), 1)
        self.assertEqual(memory.exempt_blocks(self.values), {})

    def test_helper_names_are_reserved(self):
        for name in ('word', 'mask', 'words'):
            changed = copy.deepcopy(self.values)
            changed['exempt'][name] = changed['exempt'].pop('gpio_a')
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'block name'):
                memory.exempt_blocks(changed, rules=[(self.component, self.rules)])

    def test_duplicate_negative_boolean_and_overflow_bits_fail(self):
        overflow = 32 * (self.rules['reservation_bytes'] // 4 - self.rules['prefix_words'])
        duplicate = self.values['exempt']['gpio_b']['bit']
        for bit in (duplicate, -1, True, overflow):
            changed = copy.deepcopy(self.values)
            changed['exempt']['gpio_a']['bit'] = bit
            with self.subTest(bit=bit), self.assertRaisesRegex(ValueError, 'bit|reservation'):
                memory.exempt_blocks(changed, rules=[(self.component, self.rules)])

    def test_always_reset_and_unknown_blocks_fail(self):
        for region in (*self.rules['ineligible_regions'], 'missing'):
            changed = copy.deepcopy(self.values)
            changed['exempt']['gpio_a']['region'] = region
            with self.subTest(region=region), self.assertRaisesRegex(ValueError, 'eligible MMIO block'):
                memory.exempt_blocks(changed, rules=[(self.component, self.rules)])

    def test_duplicate_block_address_and_bad_offsets_fail(self):
        changed = copy.deepcopy(self.values)
        changed['exempt']['gpio_b']['region'] = 'gpio_a'
        with self.assertRaisesRegex(ValueError, 'Duplicate exempt block address'):
            memory.exempt_blocks(changed, rules=[(self.component, self.rules)])
        for offset in (-1, 1, True, 4096):
            changed = copy.deepcopy(self.values)
            changed['exempt']['gpio_a']['offset'] = offset
            with self.subTest(offset=offset), self.assertRaisesRegex(ValueError, 'offset'):
                memory.exempt_blocks(changed, rules=[(self.component, self.rules)])

    def test_sparse_map_expands_hardware_sdk_and_decode(self):
        anchor = 'gpio_a = { bit = 0, region = "gpio_a" }'
        self.assertEqual(self.original.count(anchor), 1)
        self.map.write_text(self.original.replace(anchor, 'gpio_a = { bit = 33, region = "gpio_a" }'))
        header = self.generate()
        self.assertIn('uint32_t exempt[2]', header)
        self.assertIn(f"PRISM_WATCHDOG_EXEMPT1_OFFSET 0x{4 * (self.rules['prefix_words'] + 1):08x}", header)
        selected = self.select()
        bank = (selected.generated / 'soc_peripherals.sv').read_text()
        self.assertIn('.EXEMPT_WORDS(2)', bank)
        self.assertIn('exempt_snapshot[1][1]', bank)
        watchdog = next(device for device in selected.peripherals if device['name'] == 'watchdog')
        self.assertEqual(watchdog['bytes'], 4 * (self.rules['prefix_words'] + 2))
        self.assertIn('uint32_t exempt[2]', (selected.generated / 'prism_memory_map.h').read_text())

    def test_uninstalled_bits_are_masked_and_controller_is_always_reset(self):
        selected = self.select()
        bank = (selected.generated / 'soc_peripherals.sv').read_text()
        installed = [d for d in selected.peripherals if d['exempt_bit'] is not None]
        mask = sum(1 << d['exempt_bit'] for d in installed)
        self.assertIn(f".EXEMPT_MASK(32'h{mask:x})", bank)
        self.assertIn("irq_reset(.clk(bus.clk)", bank)
        self.assertIn(".hold_reset(reset_active && !1'b0)", bank)
        self.assertIn('.reset_acknowledge(reset_acknowledge)', bank)
        for device in installed:
            self.assertIn(f"mmio_exempt_adapter {device['name']}_transport", bank)

    def test_second_instance_in_same_region_needs_its_own_binding(self):
        extra = f'''
[peripherals.second_gpio]
component = "{fixture_input("scalar", "peripherals", "gpio_a", "component")}"
region = "gpio_a"
offset = 64
interrupt = "gpio_b"
connections = {{ gpio_in = "second_in", gpio_out = "second_out", gpio_oe = "second_oe" }}
'''
        used = {block['bit'] for block in self.values['exempt'].values()}
        free = min(set(range(len(used) + 1)) - used)
        diagnostic = "second_gpio: installed eligible block in region 'gpio_a' at offset 0x40"
        with self.assertRaisesRegex(ValueError, diagnostic) as raised:
            self.select(extra)
        entry = str(raised.exception).splitlines()[-1]
        self.assertEqual(entry, f'second_gpio = {{ bit = {free}, region = "gpio_a", offset = 0x40 }}')
        anchor = '[exempt]\n'
        self.assertEqual(self.original.count(anchor), 1)
        self.map.write_text(self.original.replace(anchor, anchor + entry + '\n'))
        selected = self.select(extra)
        bank = (selected.generated / 'soc_peripherals.sv').read_text()
        self.assertIn('second_gpio_reset', bank)
        self.assertIn(f'exempt_snapshot[{free // 32}][{free % 32}]', bank)


if __name__ == '__main__':
    unittest.main()
