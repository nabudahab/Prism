"""Check the RV32 grammar and the package-to-compiler contract.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_isa_config
"""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts.build import isa, manifests
from scripts.build.components import Components
from scripts.build.software import validate_compiler
from tests.soc_inputs import fixture_tile
from verification.generate_stress import generate_program

ROOT = Path(__file__).resolve().parents[1]
GCC = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'


class ISASyntaxTests(unittest.TestCase):
    """Check RV32 ISA parsing, extension implication and compiler ABI validation."""

    def test_core_option_domains_and_defaults(self):
        core = {'microarchitecture_options': {'MODE': {'values': ['slow', 'fast']},
                                               'BITS': {'range': [1, 8], 'default': 2}}}
        with self.assertRaisesRegex(ValueError, 'missing.*MODE'):
            isa.configuration(core, __file__)
        core['microarchitecture'] = {'MODE': 'fast'}
        header = isa.configuration(core, __file__)
        self.assertIn('`define PRISM_CORE_MODE "fast"', header)
        self.assertIn("`define PRISM_CORE_BITS 32'sd2", header)
        for name, value in [('MODE', 'other'), ('BITS', 0), ('BITS', True), ('TYPO', 2)]:
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, name):
                isa.configuration(dict(core, microarchitecture={'MODE': 'fast', name: value}), __file__)

    def test_rv32_grammar_and_g_shorthand(self):
        profiles = {
            'rv32e_m_ac_zba_svinval_xexample': ('e', 'm', 'a', 'c', 'zba', 'svinval', 'xexample'),
            'rv32imafdcv_zve32x': ('i', 'm', 'a', 'f', 'd', 'c', 'v', 'zve32x'),
            'rv32gc': ('i', 'm', 'a', 'f', 'd', 'zicsr', 'zifencei', 'c'),
        }
        for march, expected in profiles.items():
            with self.subTest(march=march):
                self.assertEqual(isa.parse(march), expected)
        self.assertEqual(isa.format_march({'i', 'm', 'f', 'zicsr', 'zifencei'}),
                         'rv32imf_zicsr_zifencei')

    def test_bad_profiles_identify_the_offending_part(self):
        cases = (
            ('rv64i', 'rv64i'), ('rv32u', 'rv32u'), ('rv32ief', 'conflicting.*e'),
            ('rv32ifm', 'must precede'), ('rv32ig', 'conflicting.*g'),
            ('rv32i_zba_zba', 'repeated.*zba'), ('rv32gc_zicsr', 'repeated.*zicsr'),
            ('rv32i_mm', 'repeated.*m'), ('rv32i_zba_m', 'follow a named extension'),
            ('rv32i_Zba', 'Zba'), ('rv32izba', 'zba'), ('rv32i_other', 'other'),
            ('rv32i__zba', "invalid extension spelling ''"), ('rv32i2p1_m', 'version.*2p1'),
            ('rv32im2p0a', 'version.*m2p0'), ('rv32im_zba2', 'version.*zba2'),
        )
        for march, diagnostic in cases:
            with self.subTest(march=march), self.assertRaisesRegex(ValueError, diagnostic):
                isa.parse(march)

    def test_requested_extensions_can_be_implied_by_the_native_isa(self):
        profiles = (
            (['i', 'm', 'a', 'b'], 'rv32i_zmmul_zaamo_zalrsc_zba_zbb_zbs'),
            (['i', 'c'], 'rv32i_zca'),
            (['i', 'c', 'q'], 'rv32ifd_zcf_zcd'),
            (['i', 'm', 'a', 'f', 'd', 'zicsr', 'zifencei'], 'rv32g'),
        )
        for native, march in profiles:
            with self.subTest(native=native, march=march):
                self.assertEqual(validate_compiler({'native_extensions': native}, march),
                                 {'march': march, 'abi': 'ilp32'})
        for native, missing in ((['i', 'c'], 'zcf'), (['i', 'c', 'f'], 'zcd'),
                                (['i', 'zalrsc'], 'a')):
            march = 'rv32ia' if missing == 'a' else f'rv32i_{missing}'
            with self.subTest(native=native, march=march):
                with self.assertRaisesRegex(ValueError, f'unavailable native extensions: {missing}'):
                    validate_compiler({'native_extensions': native}, march)

    def test_common_profile_keeps_what_every_hart_implements(self):
        pipeline = {'native_extensions': ['i', 'm', 'a', 'c', 'zicsr', 'zifencei'], 'compiler_abi': 'ilp32'}
        compact = {'native_extensions': ['i', 'a', 'c', 'zicsr', 'zifencei']}
        extended = {'native_extensions': ['i', 'm', 'a', 'c', 'b', 'zicsr', 'zifencei', 'zbkb', 'zcb', 'zcmp'],
                    'custom_extensions': ['xh3misa']}
        profile = isa.common_profile([pipeline, compact, extended])
        self.assertEqual((profile['march'], profile['abi']), ('rv32iac_zicsr_zifencei', 'ilp32'))
        self.assertEqual(profile['custom_extensions'], [])
        self.assertNotIn('m', profile['native_extensions'])
        self.assertEqual(isa.common_profile([extended, extended])['custom_extensions'], ['xh3misa'])
        # A custom extension that every hart implements stays out of a march
        # that no hart's compiler_march requests.
        requested = {**extended, 'native_extensions': [*extended['native_extensions'], 'xh3misa'],
                     'compiler_march': 'rv32imacb_zicsr_zifencei_zbkb_zcb_zcmp'}
        pair = isa.common_profile([requested, requested])
        self.assertEqual(pair['march'], 'rv32imacb_zbkb_zcb_zcmp_zicsr_zifencei')
        self.assertIn('xh3misa', pair['native_extensions'])
        # One RV32E hart limits every hart to 16 registers and its ABI.
        reduced = isa.common_profile([{'native_extensions': ['e', 'c', 'zicsr']}, pipeline])
        self.assertEqual((reduced['march'], reduced['abi']), ('rv32ec_zicsr', 'ilp32e'))
        with self.assertRaisesRegex(ValueError, 'at least one hart'):
            isa.common_profile([])

    def test_abi_defaults_and_requirements(self):
        for march, abi, expected in (
                ('rv32e', None, 'ilp32e'), ('rv32g', None, 'ilp32'), ('rv32if', 'ilp32f', 'ilp32f'),
                ('rv32id', 'ilp32f', 'ilp32f'), ('rv32iq', 'ilp32d', 'ilp32d')):
            with self.subTest(march=march, abi=abi):
                self.assertEqual(isa.validate_abi(isa.parse(march), abi), expected)
        for march, abi, diagnostic in (
                ('rv32i', 'lp64', 'Invalid RV32 ABI'), ('rv32e', 'ilp32', 'RV32E uses ilp32e'),
                ('rv32i', 'ilp32e', 'incompatible'), ('rv32i', 'ilp32f', 'requires the F extension'),
                ('rv32if', 'ilp32d', 'requires the D extension')):
            with self.subTest(march=march, abi=abi), self.assertRaisesRegex(ValueError, diagnostic):
                isa.validate_abi(isa.parse(march), abi)


@unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
class ISAConfigTests(unittest.TestCase):
    """Check consistency between requested ISA and elaborated core constants."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def fixture_core(self, *, f_enabled, reservation, requested=None, abi=None, lanes=None):
        """Write a fixture core; lanes, when given, becomes the package's RETIREMENT_LANES expression."""
        package = self.root / 'core_uarch_pkg.vh'
        retirement_lanes = f'    localparam int RETIREMENT_LANES = {lanes};\n' if lanes is not None else ''
        package.write_text('''`include "core_config.vh"
package core_uarch_pkg;
    localparam bit F_AVAILABLE = (`PRISM_CORE_SCALE * 3 + 1) == 7;
`ifdef PRISM_ISA_F
    localparam bit F = F_AVAILABLE && `PRISM_ISA_F;
`else
    localparam bit F = F_AVAILABLE;
`endif
    localparam string ISA_MARCH = {"rv32i", F ? "f" : "", "_zicsr"};
    localparam logic [25:0] ISA_EXTENSIONS = (26'd1 << 8) | (26'(F) << 5);
    localparam string ISA_CUSTOM_EXTENSIONS = "";
    localparam int RESERVATION_BYTES = `PRISM_CORE_RESERVATION_BYTES;
''' + retirement_lanes + '''endpackage
''')
        manifest = self.root / 'core.toml'
        manifest.write_text('name = "isa_fixture"\n'
                            'uarch = "core_uarch_pkg.vh"\n'
                            'files = ["core_uarch_pkg.vh"]\ninclude_dirs = ["."]\n'
                            'retirement_stream = false\n'
                            + (f'isa = "{requested}"\n' if requested is not None else '')
                            + f'[microarchitecture]\nSCALE = {2 if f_enabled else 1}\n'
                            f'RESERVATION_BYTES = {reservation}\n'
                            '[capabilities]\nxlen = 32\nstatus = "partial"\n'
                            'evidence = ["core_uarch_pkg.vh"]\nlimitations = []\n'
                            + (f'compiler_abi = "{abi}"\n' if abi is not None else ''))
        return manifests.load(manifest, manifests.COMPONENT)

    def test_a_setting_that_no_package_macro_reads_is_rejected(self):
        core = self.fixture_core(f_enabled=False, reservation=4)
        core['microarchitecture']['RESERVATION_BYTE'] = 8
        with self.assertRaisesRegex(ValueError, 'reads no microarchitecture setting named RESERVATION_BYTE$'):
            isa.configuration(core, self.root / 'core_uarch_pkg.vh')

    def test_each_core_can_drop_optional_single_letter_extensions(self):
        paths = sorted((ROOT / 'source/core_tiles').glob('*/core.toml'))
        self.assertTrue(paths)
        for path in paths:
            with self.subTest(core=path.parent.name):
                components = Components()
                core = components.load(path)
                includes = [component.parent / name for component in components.closure(path)
                            for name in components.records[component].get('include_dirs', [])]
                _, _, resolved = isa.resolve(core, path.parent, includes)
                caps = resolved['capabilities']
                requested = core.get('isa', caps['native_march'])
                for extension in isa.parse(requested)[1:]:
                    if len(extension) == 1:
                        with self.subTest(omitted=extension):
                            remaining = set(isa.parse(requested)) - {extension}
                            reduced = isa.format_march(remaining)
                            capabilities = dict(core['capabilities'])
                            # Exercise the ISA request independently of a hard-float ABI override.
                            capabilities.pop('compiler_abi', None)
                            try:
                                _, _, variant = isa.resolve({**core, 'isa': reduced, 'capabilities': capabilities},
                                                            path.parent, includes)
                            except ValueError as error:
                                # The rejection names the extensions that need the omitted one.
                                rejected = re.search(r'unavailable native extensions: ([\w, ]+)', str(error))
                                self.assertIsNotNone(rejected, error)
                                dependent = set(rejected[1].split(', '))
                                self.assertLessEqual(dependent, {name for name in remaining if len(name) > 1})
                                reduced = isa.format_march(remaining - dependent)
                                _, _, variant = isa.resolve({**core, 'isa': reduced, 'capabilities': capabilities},
                                                            path.parent, includes)
                            self.assertEqual(variant['capabilities']['compiler_march'], reduced)

    def test_upstream_core_rejects_an_extension_without_the_ones_it_needs(self):
        path = fixture_tile('upstream', 'core')
        components = Components()
        core = components.load(path)
        includes = [component.parent / name for component in components.closure(path)
                    for name in components.records[component].get('include_dirs', [])]
        for extension, needed in (('zcb', {'c'}), ('zcmp', {'c'}), ('zclsd', {'c', 'zilsd'}), ('zbkb', {'zbb'})):
            for missing in (None, *sorted(needed)):
                with self.subTest(extension=extension, missing=missing):
                    march = isa.format_march({'i', 'zicsr', 'zifencei', extension, *needed} - {missing})
                    if missing is None:
                        _, _, resolved = isa.resolve({**core, 'isa': march}, path.parent, includes)
                        self.assertIn(extension, resolved['capabilities']['native_extensions'])
                    else:
                        with self.assertRaisesRegex(ValueError, f'isa = "{march}": .*unavailable native extensions: {extension};'):
                            isa.resolve({**core, 'isa': march}, path.parent, includes)

    def test_fixture_core_can_enable_f_and_override_the_default_abi(self):
        for enabled, requested, abi, reservation, expected in (
                (True, 'rv32if', 'ilp32f', 4, ('rv32if', 'ilp32f', 0x120)),
                (True, None, None, 8, ('rv32if_zicsr', 'ilp32', 0x120)),
                (False, 'rv32i', None, 4, ('rv32i', 'ilp32', 0x100))):
            with self.subTest(enabled=enabled, requested=requested, abi=abi):
                core = self.fixture_core(f_enabled=enabled, requested=requested, abi=abi,
                                         reservation=reservation)
                _, mask, resolved = isa.resolve(core, self.root, [self.root])
                caps = resolved['capabilities']
                self.assertEqual((caps['compiler_march'], caps['compiler_abi'], mask), expected)
                self.assertEqual('f' in caps['native_extensions'], enabled)
                self.assertEqual(caps['reservation_bytes'], reservation)
        core = self.fixture_core(f_enabled=False, requested='rv32if', reservation=4)
        with self.assertRaisesRegex(ValueError, 'unavailable native extensions: f'):
            isa.resolve(core, self.root, [self.root])

    def test_retirement_lanes_come_from_the_package_or_default_to_one(self):
        # The expression form checks that the constant is elaborated, not read as text.
        for lanes, expected in ((None, 1), ('2', 2), ('`PRISM_CORE_SCALE + 1', 3)):
            with self.subTest(lanes=lanes):
                core = self.fixture_core(f_enabled=True, reservation=4, lanes=lanes)
                _, _, resolved = isa.resolve(core, self.root, [self.root])
                self.assertEqual(resolved['capabilities']['retirement_lanes'], expected)
        for lanes in ('0', '-1'):
            with self.subTest(lanes=lanes):
                core = self.fixture_core(f_enabled=False, reservation=4, lanes=lanes)
                with self.assertRaisesRegex(ValueError, 'RETIREMENT_LANES must elaborate to a positive'):
                    isa.resolve(core, self.root, [self.root])

    def test_retirement_lanes_follow_preprocessed_package_declarations(self):
        (self.root / 'lanes.vh').write_text('localparam int RETIREMENT_LANES = 2;\n')
        for text, expected in (
                ('// RETIREMENT_LANES defaults to one', 1),
                ('`ifdef PRISM_FIXTURE_INACTIVE\nlocalparam int RETIREMENT_LANES = 2;\n`endif', 1),
                ('`include "lanes.vh"', 2)):
            with self.subTest(text=text):
                core = self.fixture_core(f_enabled=False, reservation=4)
                package = self.root / 'core_uarch_pkg.vh'
                source = package.read_text()
                self.assertEqual(source.count('endpackage'), 1)
                package.write_text(source.replace('endpackage', text + '\nendpackage'))
                _, _, resolved = isa.resolve(core, self.root, [self.root])
                self.assertEqual(resolved['capabilities']['retirement_lanes'], expected)

    def test_retirement_lanes_reject_wide_values_before_truncation(self):
        core = self.fixture_core(f_enabled=False, reservation=4)
        package = self.root / 'core_uarch_pkg.vh'
        source = package.read_text()
        self.assertEqual(source.count('endpackage'), 1)
        package.write_text(source.replace('endpackage',
            "localparam logic [63:0] RETIREMENT_LANES = 64'h1_0000_0001;\nendpackage"))
        with self.assertRaisesRegex(ValueError, 'RETIREMENT_LANES must elaborate to a positive'):
            isa.resolve(core, self.root, [self.root])

    def test_core_manifest_requires_a_boolean_retirement_stream(self):
        core = self.fixture_core(f_enabled=False, reservation=4)
        for value in (None, 'yes'):
            with self.subTest(retirement_stream=value):
                broken = {key: item for key, item in core.items() if key != 'retirement_stream'}
                if value is not None:
                    broken['retirement_stream'] = value
                with self.assertRaisesRegex(ValueError, 'retirement_stream = true or false'):
                    isa.resolve(broken, self.root, [self.root])

    def test_misa_checks_extension_bits_modes_and_custom_extensions(self):
        package = self.root / 'core_uarch_pkg.vh'
        for march, mask, custom, modes, mismatch in (
                ('rv32if', 0x100, '', [], 'F'),
                ('rv32i', 0x120, '', [], 'F'),
                ('rv32i', 0x140, '', [], 'G'),
                ('rv32i', 0x100, '', ['u'], 'U'),
                ('rv32i', 0x100, 'xfixture', [], 'X'),
                ('rv32i_xfixture', 0x800100, '', [], None),
                ('rv32i', 0x840100, 'xfixture', ['s'], None)):
            with self.subTest(march=march, mask=mask, custom=custom, modes=modes):
                package.write_text(f'''package core_uarch_pkg;
    localparam string ISA_MARCH = "{march}";
    localparam logic [25:0] ISA_EXTENSIONS = 26'h{mask:x};
    localparam string ISA_CUSTOM_EXTENSIONS = "{custom}";
endpackage
''')
                if mismatch:
                    with self.assertRaisesRegex(ValueError, f'disagree about {mismatch}'):
                        isa.evaluate(package, [self.root], privilege_modes=modes)
                else:
                    self.assertEqual(isa.evaluate(package, [self.root], privilege_modes=modes)[1], mask)


class ISAConsumerTests(unittest.TestCase):
    """Check how stress generators and counter benchmarks use the selected ISA."""

    @unittest.skipUnless(shutil.which(GCC), 'RISC-V GCC unavailable')
    def test_seeded_stress_assembles_for_both_integer_register_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for base, abi, register_count in (('i', 'ilp32', 32), ('e', 'ilp32e', 16)):
                with self.subTest(base=base):
                    march = f'rv32{base}_zicsr'
                    source = generate_program(17, 256, root, march)
                    assembly = source.read_text()
                    self.assertEqual(generate_program(17, 256, root, march).read_text(), assembly)
                    self.assertLess(max(map(int, re.findall(r'\bx(\d+)\b', assembly))), register_count)
                    for instruction in ('lw', 'sw', 'jalr'):
                        self.assertRegex(assembly, rf'(?m)^{instruction} ')
                    subprocess.run([GCC, '-march=' + march, '-mabi=' + abi, '-x', 'assembler',
                                    '-c', source, '-o', root / 'stress.o'], check=True, capture_output=True)

    def test_counter_benchmark_requires_declared_counter_csrs(self):
        from verification import minimal_benchmark

        layout = SimpleNamespace(core={'capabilities': {}}, core_path='fixture.toml')
        with self.assertRaisesRegex(ValueError, 'capabilities.benchmark_counters'):
            minimal_benchmark.run_suite(layout, None)
        layout.core['capabilities']['benchmark_counters'] = True
        layout.software_target = {'compiler': {'march': 'rv32i', 'abi': 'ilp32'}}
        with self.assertRaisesRegex(ValueError, 'require Zicsr'):
            minimal_benchmark.run_suite(layout, None)

    def test_counter_benchmark_build_uses_the_selected_compiler_target(self):
        from verification import minimal_benchmark

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            program = root / 'workload.c'
            program.write_text('void benchmark_main(void) {}\n')
            work = root / 'build'
            target = {'march': 'rv32if_zicsr', 'abi': 'ilp32f'}
            layout = SimpleNamespace(software_target={'compiler': target},
                                     generated=root, memory={'ram_bytes': 4})
            def emit_binary(*args, **kwargs):
                (work / 'program.bin').write_bytes(b'\x00' * 4)

            with patch.object(minimal_benchmark, 'execute', side_effect=emit_binary) as execute, \
                    patch.object(minimal_benchmark, 'symbols'):
                minimal_benchmark.build_program(layout, program, work)
            command = execute.call_args_list[0].args[0]
            self.assertIn('-march=rv32if_zicsr', command)
            self.assertIn('-mabi=ilp32f', command)
            # Both benchmark runners link one startup file, so workloads share addresses.
            self.assertIn(ROOT / 'benchmarks/start.S', command)


if __name__ == '__main__':
    unittest.main()
