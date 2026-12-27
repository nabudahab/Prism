"""Exercise public register-generation boundaries with independent C consumers.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_registers"""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import tomllib
import unittest
import os

from tests.soc_inputs import fixture_input, fixture_path
from scripts.build.layout import Layout
from scripts.build.memory import generate
from scripts.build.registers import copy_map
from scripts.software_target import export

ROOT = Path(__file__).resolve().parents[1]


class RegisterGeneratorTests(unittest.TestCase):
    """Validate register schemas and compile their generated C/C++/assembly consumers."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.map = self.root / 'memory.toml'
        copy_map(fixture_input('scalar', 'memory'), self.map)
        self.regions = tomllib.loads(self.map.read_text())['mmio']['regions']
        self.output = self.root / 'generated'
        self.output.mkdir()

    def generate(self):
        generate(self.root, {'memory': 'memory.toml'}, self.output)
        return (self.output / 'prism_memory_map.h').read_text()

    def register_description(self, region):
        return tomllib.loads((self.map.parent / self.regions[region]['registers']).read_text())

    def move_last_register(self, path):
        text = path.read_text()
        data = tomllib.loads(text)
        register = max(data['registers'], key=lambda item: item['offset'])
        offset = register['offset'] + 4
        anchor = f"offset = {register['offset']}\n"
        self.assertEqual(text.count(anchor), 1)
        path.write_text(text.replace(anchor, f'offset = {offset}\n'))
        return f"PRISM_{data['name'].upper()}_{register['name'].upper()}_OFFSET 0x{offset:08x}"

    def test_inherited_register_parent_updates_target_inputs_and_header(self):
        child = self.root / 'registers/gpio.toml'
        parent = self.root / 'gpio-parent.toml'
        parent.write_bytes(child.read_bytes())
        child.write_text('extends = "../gpio-parent.toml"\n')
        config = self.root / 'soc.toml'
        config.write_text(f'extends = "{fixture_path("scalar")}"\nmemory = "memory.toml"\n')
        selected = Layout(config, build_root=self.root / 'soc')
        self.assertIn(parent, selected.manifests)
        first = export(self.map, 'rv32i_zicsr', self.output)
        register_offset = self.move_last_register(parent)
        second = export(self.map, 'rv32i_zicsr', self.output)
        self.assertIn(str(parent), first['inputs'])
        self.assertNotEqual(first['inputs'][str(parent)], second['inputs'][str(parent)])
        self.assertIn(register_offset,
                      (self.output / 'prism_memory_map.h').read_text())

    def test_inherited_map_register_layout_copies_into_portable_target(self):
        component = self.root / 'registers/gpio.toml'
        component.write_text(f'extends = "{fixture_input("scalar", "peripherals", "gpio_a", "component")}"\n')
        portable_map = self.root / 'portable/memory.toml'
        copy_map(self.map, portable_map)
        expected = tomllib.loads(fixture_input('scalar', 'peripherals', 'gpio_a', 'component').read_text())
        component.unlink()
        export(portable_map, 'rv32i_zicsr', self.output)
        header = (self.output / 'prism_memory_map.h').read_text()
        for register in expected['registers']:
            self.assertIn(f"PRISM_GPIO_{register['name'].upper()}_OFFSET 0x{register['offset']:08x}", header)
        self.assertIn('#define PRISM_GPIO_A ((prism_gpio_regs_t *)', header)
        bundled = tomllib.loads((portable_map.parent / 'registers/gpio.toml').read_text())
        self.assertEqual(set(bundled), {'name', 'interfaces', 'registers'})

    def test_inherited_map_copies_as_one_merged_portable_map(self):
        from scripts.build import manifests
        child = self.root / 'child/memory.toml'
        child.parent.mkdir()
        child.write_text('extends = "../memory.toml"\nram_bytes = 0x20000\n[interrupts]\nspare = 30\n')
        portable = self.root / 'portable/memory.toml'
        copy_map(child, portable)
        merged, _ = manifests.memory_map(child)
        copied, files = manifests.memory_map(portable)
        self.assertEqual(files, [portable])
        self.assertNotIn('extends', tomllib.loads(portable.read_text()))
        self.assertEqual(copied['ram_bytes'], 0x20000)
        self.assertEqual(copied['interrupts']['spare'], 30)
        for name, region in merged['mmio']['regions'].items():
            if 'registers' in region:
                bundled = copied['mmio']['regions'][name].pop('registers')
                self.assertTrue(re.fullmatch(r'registers/[a-z0-9_]+\.toml', bundled))
                self.assertTrue((portable.parent / bundled).is_file())
                region.pop('registers')
        self.assertEqual(copied, merged)
        export(portable, 'rv32i_zicsr', self.output)
        self.assertIn('#define PRISM_RAM_BYTES 0x00020000', (self.output / 'prism_memory_map.h').read_text())

    def test_bundle_contains_only_portable_component_software_metadata(self):
        from scripts.build.registers import load
        memory = fixture_input('scalar', 'memory')
        values = tomllib.loads(memory.read_text())
        original = values['mmio']['regions']
        highest_bit = max((block['bit'] for block in values.get('exempt', {}).values()), default=0)
        counts = {'exempt_words': highest_bit // 32 + 1}
        for name, region in original.items():
            if 'registers' not in region:
                continue
            bundled = self.root / self.regions[name]['registers']
            source = memory.parent / region['registers']
            component = tomllib.loads(source.read_text())
            expected = {'name', 'interfaces', 'registers'}
            if 'exemptions' in component:
                expected.add('exemptions')
            values = tomllib.loads(bundled.read_text())
            self.assertEqual(set(values), expected)
            self.assertEqual(values.get('exemptions'), component.get('exemptions'))
            self.assertEqual(set(values['interfaces']), {'software'})
            self.assertEqual(load(bundled), load(source, array_counts=counts))

    def test_component_extent_is_checked_before_map_outputs(self):
        manifest = fixture_input('scalar', 'peripherals', 'gpio_a', 'component')
        text = manifest.read_text()
        component = tomllib.loads(text)
        extent = max(reg['offset'] + 4 for reg in component['registers'])
        size = extent - 4
        anchor = f"register_bytes = {component['register_bytes']}\n"
        self.assertEqual(text.count(anchor), 1)
        (self.root / self.regions['gpio_a']['registers']).write_text(
            text.replace(anchor, f'register_bytes = {size}\n'))
        with self.assertRaisesRegex(ValueError, f'register layout extent {extent} exceeds component register_bytes {size}'):
            self.generate()
        self.assertFalse(list(self.output.iterdir()))

    def check_header_table(self, source, description):
        # The website extractor reads the register table from the module header:
        # one contiguous // block ending on the line directly above `module`,
        # with one row per manifest register.
        match = re.search(r'((?:^//[^\n]*\n)+)^module ', source, re.M)
        self.assertIsNotNone(match, 'module header must end directly above module')
        header = match[1]
        entries = [(int(offset, 16), name) for offset, name in
                   re.findall(r'^//\s+0x([0-9a-fA-F]+)\s+([A-Z][A-Z0-9_]*)\s+', header, re.M)]
        self.assertEqual(entries, [(reg['offset'], reg['name'].upper() + ('0' if 'count' in reg else ''))
                                   for reg in description['registers']])
        for reg in description['registers']:
            for field in reg.get('fields', {}):
                self.assertRegex(header, r'\b' + re.escape(field.upper()) + r'\b')

    def test_component_directory_headers_match_registers(self):
        from scripts.build.registers import load
        for manifest in sorted((ROOT / 'source/soc/peripherals').glob('*/component.toml')):
            data = tomllib.loads(manifest.read_text())
            entry = data['entrypoints']['peripheral']
            pattern = r'^module\s+' + re.escape(entry['top']) + r'(?:\s|#|\()'
            sources = [(manifest.parent / name).read_text() for name in entry['files']]
            matches = [source for source in sources if re.search(pattern, source, re.M)]
            with self.subTest(component=data['name']):
                self.assertEqual(len(matches), 1, 'Peripheral entry point needs one matching module')
                self.check_header_table(matches[0], load(manifest))

    def test_pwm_tutorial_header_matches_its_component_registers(self):
        tutorial = (ROOT / 'docs/integration.md').read_text()
        files = dict(re.findall(r'<!-- pilot-file: (.*?) -->\n```[^\n]*\n(.*?)```', tutorial, re.S))
        self.check_header_table(files['source/soc/peripherals/pwm_lab/rtl/pwm_lab.sv'],
            tomllib.loads(files['source/soc/peripherals/pwm_lab/component.toml']))

    def test_tutorial_map_edits_leave_the_supplied_map_valid(self):
        tutorial = (ROOT / 'docs/integration.md').read_text()
        component = dict(re.findall(r'<!-- pilot-file: (.*?) -->\n```[^\n]*\n(.*?)```', tutorial, re.S))[
            'source/soc/peripherals/pwm_lab/component.toml']
        section = re.search(r'^## 3\..*?(?=^## 4\.)', tutorial, re.M | re.S)[0]
        interrupt, region, exempt = re.findall(r'^(pwm_lab = .*)$', section, re.M)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            supplied = fixture_input('scalar', 'memory')
            (root / 'component.toml').write_text(component)
            anchor, bank = re.search(r'registers = "[^"]*"', region)[0], 'registers = "component.toml"'
            edited = root / 'map.toml'
            edited.write_text(f'extends = "{supplied}"\n[interrupts]\n{interrupt}\n[exempt]\n{exempt}\n'
                              f'[mmio.regions]\n{region.replace(anchor, bank)}\n')
            generate(root, {'memory': edited.name}, root)
            header = (root / 'prism_memory_map.h').read_text()
        # The guide's table repeats the generated values.
        bit = tomllib.loads(interrupt)['pwm_lab']
        base = tomllib.loads(region)['pwm_lab']['base']
        for name, value in (('PRISM_PWM_LAB_BASE', base), ('PRISM_IRQ_PWM_LAB_BIT', bit),
                            ('PRISM_IRQ_PWM_LAB_MASK', 1 << bit), ('PRISM_IRQ_PWM_LAB_CLAIM_ID', bit + 1)):
            self.assertIn(f'#define {name} 0x{value:08x}', header)
            self.assertIn(f'| `{name}` | `0x{value:08x}` |', tutorial)

    def test_map_renames_bank_a_and_reuses_one_gpio_type(self):
        header = self.generate()
        self.assertIn(f"#define PRISM_GPIO_A_BASE 0x{self.regions['gpio_a']['base']:08x}", header)
        self.assertNotIn('PRISM_GPIO_BASE', header)
        self.assertEqual(header.count('} prism_gpio_regs_t;'), 1)
        self.assertIn('#define PRISM_GPIO_B ((prism_gpio_regs_t *)', header)
        self.assertNotIn('riscv.h', header)

    @unittest.skipUnless(shutil.which('cc') and shutil.which('c++'), 'host C/C++ compilers unavailable')
    def test_struct_offsets_qualifiers_and_assembly_constants(self):
        self.generate()
        lines = ['#include "prism_memory_map.h"', 'int main(void) {']
        for region in ('gpio_b', 'uart', 'timer', 'spi', 'pwm'):
            data = self.register_description(region)
            name = data['name']
            prefix = f'PRISM_{name.upper()}'
            base = self.regions[region]['base']
            checks = [f'(uintptr_t)PRISM_{region.upper()} == 0x{base:x}u']
            end = 0
            for register in data['registers']:
                entry = register['name']
                offset = register['offset']
                end = max(end, offset + 4 * register.get('count', 1))
                checks.append(f'offsetof(prism_{name}_regs_t, {entry}) == {offset}')
                for field, bits in register.get('fields', {}).items():
                    mask = ((1 << bits['width']) - 1) << bits['lsb']
                    checks.append(f'{prefix}_{entry.upper()}_{field.upper()}_MASK == 0x{mask:x}u')
            checks.append(f'sizeof(prism_{name}_regs_t) == {end}')
            for check in checks:
                lines.extend((f'    if (!({check})) {{', '        return 1;', '    }'))
        lines.extend(('    return 0;', '}'))
        source = self.root / 'consumer.c'
        source.write_text('\n'.join(lines) + '\n')
        for compiler, standard in (('cc', 'c11'), ('c++', 'c++11')):
            binary = self.root / compiler
            subprocess.run([compiler, '-x', 'c' if compiler == 'cc' else 'c++',
                '-std=' + standard, '-Werror', '-I', str(self.output), str(source), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
        source.write_text('#include "prism_memory_map.h"\nvoid f(void) { PRISM_GPIO_A->input = 1; }\n')
        rejected = subprocess.run(['cc', '-std=c11', '-I', str(self.output), '-c', str(source)],
                                  capture_output=True, text=True)
        self.assertNotEqual(rejected.returncode, 0, 'INPUT must reject C writes')
        assembly = self.root / 'offsets.S'
        assembly.write_text('#include "prism_memory_map.h"\n'
                            '.set gpio_set, PRISM_GPIO_A_BASE + PRISM_GPIO_SET_OFFSET\n')
        subprocess.run(['cc', '-I', str(self.output), '-c', str(assembly), '-o', str(self.root / 'offsets.o')], check=True)

    def test_new_layout_with_padding_needs_no_generator_orchestration_edit(self):
        (self.root / 'fixture_pwm.toml').write_text('''name = "fixture_pwm"
[interfaces]
software = "example_fixture_pwm_v1"
[[registers]]
name = "control"
offset = 0
access = "rw"
[registers.fields]
enable = { lsb = 3, width = 1 }
[[registers]]
name = "count"
offset = 16
access = "ro"
''')
        self.map.write_text(self.map.read_text() +
            '\nfixture_pwm = { base = 0x40200000, bytes = 0x1000, registers = "fixture_pwm.toml" }\n')
        header = self.generate()
        self.assertIn('PRISM_FIXTURE_PWM_CONTROL_ENABLE_MASK 0x00000008', header)
        self.assertIn('#define PRISM_FIXTURE_PWM ((prism_fixture_pwm_regs_t *)', header)
        self.assertIn('volatile const uint32_t count;', header)
        if shutil.which('cc'):
            source = self.root / 'padding.c'
            source.write_text('#include "prism_memory_map.h"\n'
                              '_Static_assert(offsetof(prism_fixture_pwm_regs_t, count) == 16, "count offset");\n')
            subprocess.run(['cc', '-std=c11', '-I', str(self.output), '-fsyntax-only', str(source)], check=True)

    def test_invalid_registers_fail_before_outputs_are_written(self):
        schema = self.root / 'registers/gpio.toml'
        original = schema.read_text()
        for old, new in [('offset = 4', 'offset = 2'), ('offset = 4', 'offset = 0'),
                         ('name = "output"', 'name = "input"'), ('name = "output"', 'name = "class"'),
                         ('access = "rw"', 'access = "banana"'), ('offset = 20', 'offset = 4096'),
                         ('offset = 4', 'offset = 4\nwidth = 64'), ('software = "prism_gpio_registers_v1"', 'software = true')]:
            with self.subTest(change=(old, new)):
                self.assertIn(old, original, 'Register-schema replacement anchor is missing')
                schema.write_text(original.replace(old, new))
                with self.assertRaises(ValueError):
                    self.generate()
                self.assertFalse(list(self.output.iterdir()))
        schema.write_text(original)

    def test_bad_field_geometry_and_colliding_symbols_are_rejected(self):
        schema = self.root / 'registers/uart.toml'
        original = schema.read_text()
        for old, new in [('lsb = 0, width = 1', 'lsb = 32, width = 1'),
                         ('lsb = 0, width = 1', 'lsb = 0, width = 33'),
                         ('lsb = 1, width = 1', 'lsb = 0, width = 1'),
                         ('lsb = 0, width = 1', 'lsb = 0')]:
            with self.subTest(change=(old, new)):
                self.assertIn(old, original, 'Register-field replacement anchor is missing')
                schema.write_text(original.replace(old, new))
                with self.assertRaises(ValueError):
                    self.generate()
        schema.write_text(original)
        self.map.write_text(self.map.read_text() + '\nuart_status_rx_valid_mask = { base = 0x40200000, bytes = 0x1000, registers = "registers/gpio.toml" }\n')
        with self.assertRaisesRegex(ValueError, 'collide'):
            self.generate()

    def test_pointer_collision_with_an_existing_base_is_rejected(self):
        self.map.write_text(self.map.read_text() +
            '\ngpio_a_base = { base = 0x40200000, bytes = 0x1000, registers = "registers/gpio.toml" }\n')
        with self.assertRaisesRegex(ValueError, 'pointers collide'):
            self.generate()

    def test_bundled_map_rebases_quoted_keys_and_literal_paths(self):
        self.assertIn('registers = "registers/gpio.toml"', self.map.read_text())
        self.map.write_text(self.map.read_text().replace('registers = "registers/gpio.toml"',
            "'registers' = 'registers/gpio.toml'"))
        copied = self.root / 'external/map.toml'
        copy_map(self.map, copied)
        self.assertIn('"registers/gpio.toml"', copied.read_text())
        self.assertTrue((copied.parent / 'registers/gpio.toml').is_file())

    def test_bundle_rewrites_only_register_paths_including_multiline_strings(self):
        layout = next(region['registers'] for region in self.regions.values() if 'registers' in region)
        (self.root / 'alias.toml').write_bytes((self.root / layout).read_bytes())
        copied = self.root / 'external/map.toml'
        comment = '# Example: registers = "alias.toml"'
        description = 'Use registers = "alias.toml" in the source map.'
        for path in ('registers = "alias.toml"', '"registe\\u0072s" = "alias.toml"',
                     "registers = '''alias.toml'''", 'registers = """\nalias.toml"""'):
            with self.subTest(path=path):
                text = f'{comment}\n[mmio.regions.sensor]\nbase = 0\nbytes = 4096\n{path}\n'
                self.map.write_text(text + f"description = '{description}'\n")
                copy_map(self.map, copied)
                region = tomllib.loads(copied.read_text())['mmio']['regions']['sensor']
                self.assertEqual(region['registers'], layout)
                self.assertEqual(region['description'], description)
                self.assertIn(comment, copied.read_text())
                self.assertTrue((copied.parent / region['registers']).is_file())

    def test_bundle_keeps_distinct_templates_for_the_same_register_type(self):
        component = ('name = "bank"\n[interfaces]\nsoftware = "bank"\n'
                     '[[registers]]\nname = "data"\noffset = 0\naccess = "rw"\n')
        (self.root / 'variable.toml').write_text(component + 'count = "exempt_words"\n')
        (self.root / 'fixed.toml').write_text(component + 'count = 1\n')
        self.map.write_text(
            '[mmio.regions.a]\nbase = 0\nbytes = 16\nregisters = "variable.toml"\n'
            '[mmio.regions.b]\nbase = 16\nbytes = 16\nregisters = "fixed.toml"\n'
            '[mmio.regions.c]\nbase = 32\nbytes = 16\nregisters = "variable.toml"\n')
        copied = self.root / 'external/map.toml'
        copy_map(self.map, copied)
        regions = tomllib.loads(copied.read_text())['mmio']['regions']
        self.assertEqual(regions['a']['registers'], regions['c']['registers'])
        for name, count in (('a', 'exempt_words'), ('b', 1)):
            description = copied.parent / regions[name]['registers']
            self.assertEqual(tomllib.loads(description.read_text())['registers'][0]['count'], count)

    def test_bundle_ignores_comment_text_that_is_not_a_toml_string(self):
        comment = r'# registers = "C:\not\valid\q"'
        self.map.write_text(comment + '\n' + self.map.read_text())
        copied = self.root / 'external/map.toml'
        copy_map(self.map, copied)
        self.assertIn(comment, copied.read_text())

    def test_inherited_descriptions_round_trip_unicode_scalars(self):
        child = self.root / 'child.toml'
        child.write_text('extends = "memory.toml"\n[mmio.regions.sensor]\n'
                         'base = 0x40200000\nbytes = 4096\ndescription = "Sensor \\U0001F4E1\\u007f"\n')
        copied = self.root / 'external/map.toml'
        copy_map(child, copied)
        region = tomllib.loads(copied.read_text())['mmio']['regions']['sensor']
        self.assertEqual(region['description'], 'Sensor \U0001F4E1\x7f')

    def test_missing_and_conflicting_descriptions_are_rejected(self):
        gpio = self.root / 'registers/gpio.toml'
        other = self.root / 'other.toml'
        self.assertIn('access = "rw"', gpio.read_text())
        other.write_text(gpio.read_text().replace('access = "rw"', 'access = "wo"', 1))
        self.assertIn('gpio_b = { base = 0x40011000, bytes = 0x1000, registers = "registers/gpio.toml"',
                      self.map.read_text())
        self.map.write_text(self.map.read_text().replace(
            'gpio_b = { base = 0x40011000, bytes = 0x1000, registers = "registers/gpio.toml"',
            'gpio_b = { base = 0x40011000, bytes = 0x1000, registers = "other.toml"'))
        with self.assertRaisesRegex(ValueError, 'Conflicting'):
            self.generate()
        other.unlink()
        with self.assertRaises(FileNotFoundError):
            self.generate()

    def test_schema_edit_updates_export_and_records_provenance(self):
        target = export(self.map, 'rv32i_zicsr', self.output)
        schema = self.root / 'registers/gpio.toml'
        before = target['inputs'][str(schema)]
        register_offset = self.move_last_register(schema)
        changed = export(self.map, 'rv32i_zicsr', self.output)
        self.assertNotEqual(before, changed['inputs'][str(schema)])
        self.assertIn(register_offset, (self.output / 'prism_memory_map.h').read_text())
        self.assertEqual((self.output / 'riscv.h').read_bytes(),
                         (ROOT / 'firmware/include/riscv.h').read_bytes())


class RiscvHelpersTests(unittest.TestCase):
    """Compile standalone ISA wrappers for both XLENs and C/C++ linkage."""
    @unittest.skipUnless(shutil.which((os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc')), 'RISC-V GCC unavailable')
    def test_standalone_isa_header_compiles_c_and_cpp_for_rv32(self):
        # Exercise every wrapper without a memory map or generated SoC header.
        source = """#include "riscv.h"
#define SCRATCH_CSR 0x340
unsigned long helpers(unsigned long *p) {
    csr_write(SCRATCH_CSR, (*p)++);
    csr_set(mscratch, 2);
    csr_clear(mscratch, 1);
    unsigned long old = csr_swap(mscratch, 7);
    old ^= csr_read(SCRATCH_CSR);
    old ^= cycles() ^ instret();
    old ^= (unsigned long)cycles64();
    old ^= (unsigned long)instret64();
    nop(); wfi();
    fence(); fence_i();
    return old;
}
"""
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'helpers.c'
            path.write_text(source)
            for language in ('c', 'c++'):
                subprocess.run([(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'), '-x', language,
                    '-march=rv32i_zicsr_zifencei', '-mabi=ilp32',
                    '-Os', '-ffreestanding', '-Wall', '-Wextra', '-Werror',
                    '-I', str(ROOT / 'firmware/include'), '-c', str(path),
                    '-o', str(Path(directory) / (language + '.o'))], check=True)


if __name__ == '__main__':
    unittest.main()
