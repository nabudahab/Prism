"""Check verification input fingerprints and the Spike launch contract.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_program_inputs
"""
import os
from pathlib import Path
import shutil
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from tests.soc_inputs import fixture_input, fixture_path
from scripts.build.layout import Layout
from scripts.build.registers import copy_map
from verification import program_io
from verification.program_io import build_fingerprint, reference_fingerprint


def prepare_ram_edge(test, root):
    memory = root / 'memory.toml'
    copy_map(fixture_input('scalar', 'memory'), memory)
    text = memory.read_text()
    # Both endpoints fall inside Spike pages. The program writes the
    # final word, then checks that the following word faults on load.
    base = 0x90000010
    size = 0x6010
    for key, old, new in [('ram_base', '0x80000000', hex(base)), ('ram_bytes', '65536', str(size))]:
        anchor = f'{key} = {old}\n'
        test.assertEqual(text.count(anchor), 1)
        text = text.replace(anchor, f'{key} = {new}\n')
    memory.write_text(text)
    config = root / 'soc.toml'
    config.write_text(f'extends = "{fixture_path("scalar")}"\nmemory = "memory.toml"\n')
    layout = Layout(config, build_root=root / 'layout')
    program = root / 'edge.S'
    program.write_text("""
    la t0, handler
    csrw mtvec, t0
    la t0, __stack_top
    li t1, 42
    sw t1, -4(t0)
    lw t1, 0(t0)
    wfi
handler:
    csrr t1, mcause
    sw t1, -8(t0)
    wfi
    .org PRISM_RAM_BYTES - 4
    .word 0x12345678
""")
    work = root / 'program'
    program_io.prepare_program(program, work, layout=layout)
    return layout, work, base, size


class ProgramInputTests(unittest.TestCase):
    """Check image placement, model fingerprints, Spike ISA, hart and boot arguments
    and the final-RAM comparison."""

    def test_external_manifest_and_source_content_invalidate_the_model(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / 'soc.toml'
            source = root / 'unit.sv'
            manifest.write_text('name = "external"\n')
            source.write_text('module unit; endmodule\n')
            inputs = [fixture_path('scalar'), manifest, source]
            first = build_fingerprint(inputs)
            self.assertEqual(first, build_fingerprint(reversed(inputs)))
            source.write_text('module unit; wire changed; endmodule\n')
            self.assertNotEqual(first, build_fingerprint(inputs))
            source.write_text('module unit; endmodule\n')
            manifest.write_text('name = "changed"\n')
            self.assertNotEqual(first, build_fingerprint(inputs))

    def test_fingerprints_use_relative_names_only_inside_the_checkout(self):
        with tempfile.TemporaryDirectory() as directory:
            trees = [Path(directory) / name for name in ('project', 'project-copy')]
            fingerprints = []
            for tree in trees:
                tree.mkdir()
                source = tree / 'design.sv'
                source.write_text('module design; endmodule\n')
                with patch.object(program_io, 'ROOT', tree):
                    fingerprints.append(build_fingerprint([source]))
            self.assertEqual(*fingerprints)
            with patch.object(program_io, 'ROOT', trees[0]):
                self.assertNotEqual(fingerprints[0], build_fingerprint([trees[1] / 'design.sv']))

    def test_spike_adapter_identity_tracks_headers_libraries_and_compiler(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            includes = root / 'spike'
            libraries = root / 'lib'
            (includes / 'riscv').mkdir(parents=True)
            libraries.mkdir()
            header = includes / 'riscv/processor.h'
            library = libraries / 'libriscv.a'
            header.write_text('typedef int word;\n')
            library.write_bytes(b'first-library')
            first = reference_fingerprint(includes, libraries)
            self.assertEqual(first, reference_fingerprint(includes, libraries))
            header.write_text('typedef long word;\n')
            second = reference_fingerprint(includes, libraries)
            self.assertNotEqual(first, second)
            library.write_bytes(b'replacement-library')
            third = reference_fingerprint(includes, libraries)
            self.assertNotEqual(second, third)
            with patch.dict('os.environ', {'CXX': 'different-host-compiler'}):
                self.assertNotEqual(third, reference_fingerprint(includes, libraries))

    def test_ci_workers_reuse_only_the_matching_spike_adapter(self):
        def compile_adapter(command, log):
            Path(command[-1]).touch()

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with patch.dict(os.environ, PRISM_CI_SPIKE=str(root / 'shared'), CCACHE_DIR=''), \
                    patch.object(program_io, 'execute', side_effect=compile_adapter) as build:
                header = root / 'adapter.h'
                header.write_text('typedef int word;')
                with patch.dict(os.environ, PRISM_VERIFY_ROOT=str(root / 'one')):
                    first = program_io.reference_adapter(root, root)
                with patch.dict(os.environ, PRISM_VERIFY_ROOT=str(root / 'two')):
                    self.assertEqual(first, program_io.reference_adapter(root, root))
                    self.assertEqual(build.call_count, 1)
                    header.write_text('typedef long word;')
                    self.assertNotEqual(first, program_io.reference_adapter(root, root))
                    self.assertEqual(build.call_count, 2)

    def test_ci_links_cached_adapter_against_each_jobs_libraries(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            env = dict(PRISM_CI_SPIKE=str(root / 'shared'), CCACHE_DIR=str(root / 'cache'))
            with patch.dict(os.environ, env), \
                    patch.object(program_io.shutil, 'which', return_value=__file__), \
                    patch.object(program_io, 'execute') as build:
                program_io.reference_adapter(root, root / 'lib')
                compile_call, link = build.call_args_list
                self.assertEqual(compile_call.args[0][0], 'ccache')
                self.assertEqual(compile_call.kwargs['env']['CCACHE_NODIRECT'], '1')
                self.assertIn(compile_call.args[0][-1], link.args[0])
                self.assertIn(root / 'lib', link.args[0])
                self.assertIn('-lriscv', link.args[0])

    @unittest.skipUnless(shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                         'RISC-V GCC unavailable')
    def test_assembly_uses_the_selected_ram_origin_and_capacity(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            _, work, base, size = prepare_ram_edge(self, root)
            elf = (work / 'program.elf').read_bytes()
            self.assertEqual(int.from_bytes(elf[24:28], 'little'), base)
            words = (work / 'image.hex').read_text().splitlines()
            self.assertEqual(len(words), size // 4)
            self.assertEqual(words[-1], "12345678")
            self.assertEqual(int(words[0], 16), int.from_bytes((work / 'program.bin').read_bytes()[:4], 'little'))

    def test_spike_isa_names_reservation_sets_larger_than_a_word(self):
        def isa(march, size=None):
            capabilities = {'compiler_march': march}
            if size is not None:
                capabilities['reservation_bytes'] = size
            return program_io.spike_isa(capabilities)
        self.assertEqual(isa('rv32ima_zicsr_zifencei'), 'rv32ima_zicsr_zifencei')
        self.assertEqual(isa('rv32ima_zicsr_zifencei', 4), 'rv32ima_zicsr_zifencei')
        self.assertEqual(isa('rv32ima_zicsr_zifencei', 8), 'rv32ima_zicsr_zifencei_za8rs')
        self.assertEqual(isa('rv32i_zicsr_zalrsc', 64), 'rv32i_zicsr_zalrsc_za64rs')
        # Without LR/SC the set size has no architectural effect.
        self.assertEqual(isa('rv32im_zicsr_zifencei', 8), 'rv32im_zicsr_zifencei')
        with self.assertRaisesRegex(ValueError, '4 to 512 bytes; this core reserves 1024'):
            isa('rv32ia_zicsr', 1024)

    def test_spike_isas_emits_per_hart_list_for_heterogeneous_tiles(self):
        tile0 = SimpleNamespace(core={'capabilities': {'compiler_march': 'rv32imac_zicsr_zifencei',
                                                       'reservation_bytes': 16}})
        tile1 = SimpleNamespace(core={'capabilities': {'compiler_march': 'rv32iac_zicsr_zifencei',
                                                       'reservation_bytes': 4}})
        mixed = SimpleNamespace(multitile=True, tiles=[tile0, tile1],
                                core={'capabilities': {'compiler_march': 'rv32iac_zicsr_zifencei'}})
        uniform = SimpleNamespace(multitile=True, tiles=[tile0, tile0],
                                  core={'capabilities': {'compiler_march': 'rv32imac_zicsr_zifencei',
                                                         'reservation_bytes': 16}})
        self.assertEqual(program_io.spike_isas(mixed, 2),
                         'rv32imac_zicsr_zifencei_za16rs,rv32iac_zicsr_zifencei')
        self.assertEqual(program_io.spike_isas(mixed, 1), 'rv32imac_zicsr_zifencei_za16rs')
        self.assertEqual(program_io.spike_isas(uniform, 2), 'rv32imac_zicsr_zifencei_za16rs')
        with self.assertRaisesRegex(ValueError, 'Expected at least 3'):
            program_io.spike_isas(mixed, 3)

    def test_reference_command_passes_per_hart_isas_for_heterogeneous_tiles(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            entry = 0x80000000
            (work / 'program.elf').write_bytes(bytes(24) + entry.to_bytes(4, 'little'))
            tile0 = SimpleNamespace(core={'capabilities': {'compiler_march': 'rv32imac_zicsr_zifencei'}})
            tile1 = SimpleNamespace(core={'capabilities': {'compiler_march': 'rv32iac_zicsr_zifencei'}})
            layout = SimpleNamespace(
                multitile=True,
                tiles=[tile0, tile1],
                core={'capabilities': {'compiler_march': 'rv32iac_zicsr_zifencei'}},
                software_target={'hart_count': 2},
                memory={'ram_bytes': 4096},
            )
            store = Mock()
            store.cache.return_value = work
            spike = {'SPIKE_ROOT': directory, 'SPIKE_LIB': directory}
            with patch.dict(os.environ, spike), \
                    patch.object(program_io, 'write_reference_mask'), \
                    patch.object(program_io, 'reference_fingerprint', return_value='fingerprint'), \
                    patch.object(program_io, 'store', return_value=store), \
                    patch.object(program_io, 'execute'):
                command = program_io.reference_command(work, layout=layout, rtl_input=True)
            self.assertEqual(command[6], 'rv32imac_zicsr_zifencei,rv32iac_zicsr_zifencei')
            self.assertEqual(command[9], 2)

    def test_reference_command_uses_the_software_target_hart_count(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            entry = 0x80000000
            (work / 'program.elf').write_bytes(bytes(24) + entry.to_bytes(4, 'little'))
            layout = SimpleNamespace(software_target={'hart_count': 4},
                                     memory={'ram_bytes': 4096, 'mmio': {'base': 0x40000000, 'bytes': 0x1000}})
            store = Mock()
            store.cache.return_value = work
            spike = {'SPIKE_ROOT': directory, 'SPIKE_LIB': directory}
            with patch.dict(os.environ, spike), \
                    patch.object(program_io, 'write_reference_mask'), \
                    patch.object(program_io, 'reference_fingerprint', return_value='fingerprint'), \
                    patch.object(program_io, 'store', return_value=store), \
                    patch.object(program_io, 'execute'):
                command = program_io.reference_command(work, isa='rv32i', layout=layout)
                replay = program_io.reference_command(work, isa='rv32i', layout=layout, harts=1, rtl_input=True)
            self.assertEqual(command[-4:], [entry, 1, 4, '--mmio-window=1073741824:4096'])
            self.assertEqual(replay[-4:], [entry, 1, 1, '--rtl-stdin'])

    def boot_layout(self, **memory):
        """Two harts, one interrupt controller and an unrelated bank with matching register names."""
        controller = {'interrupt_controller': {'software_port': 'msip'},
                      'registers': [{'name': 'msip_set', 'offset': 0x20}, {'name': 'msip_clear', 'offset': 0x24}]}
        return SimpleNamespace(
            software_target={'hart_count': 2},
            assembly={'interfaces': {'application_restart': program_io.RESTART_CONTRACT}},
            memory={'ram_base': 0x80000000, 'ram_bytes': 4096, 'rom_base': 0x00010000, 'rom_bytes': 0x100,
                    'mmio': {'base': 0x40000000, 'bytes': 0x10000,
                             'regions': {'irq': {'base': 0x40002000, 'bytes': 0x1000}}}, **memory},
            peripherals=[{'base': 0x40003000, 'data': {'registers': controller['registers']}},
                         {'base': 0x40002000, 'data': controller}])

    def test_restart_rom_enters_the_restart_path_from_the_rom_base(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            layout = self.boot_layout()
            (root / 'program.bin').write_bytes(bytes(range(0x46)))
            words = program_io.restart_rom(root, root, layout=layout).read_bytes()
            words = [int.from_bytes(words[i:i + 4], 'little') for i in range(0, len(words), 4)]
            self.assertEqual(len(words), 0x100 // 4)
            # lui t0, 0x10; jalr x0, 0x40(t0)
            self.assertEqual(words[:2], [0x000102b7, 0x04028067])
            self.assertEqual(words[2], int.from_bytes(bytes(range(8, 12)), 'little'))
            self.assertEqual(words[0x44 // 4], 0x4544)  # the partial final word is zero-filled
            self.assertEqual(set(words[0x48 // 4:]), {0x13})
            (root / 'program.bin').write_bytes(bytes(0x104))
            with self.assertRaisesRegex(ValueError, 'must fit within the 256-byte ROM'):
                program_io.restart_rom(root, root, layout=layout)
            layout.assembly = {'interfaces': {}}
            with self.assertRaisesRegex(ValueError, program_io.RESTART_CONTRACT):
                program_io.restart_rom(root, root, layout=layout)

    def test_software_interrupt_registers_come_from_the_installed_controller(self):
        layout = self.boot_layout()
        self.assertEqual(program_io.software_interrupt_registers(layout), (0x40002020, 0x40002024))
        layout.peripherals[1]['data'] = {'interrupt_controller': {}, 'registers': []}
        self.assertIsNone(program_io.software_interrupt_registers(layout))

    def test_software_interrupt_registers_follow_a_relocated_controller(self):
        layout = self.boot_layout()
        layout.peripherals[1]['base'] = 0x40000000
        self.assertEqual(program_io.software_interrupt_registers(layout), (0x40000020, 0x40000024))

    def test_a_booted_reference_starts_every_hart_at_the_rom_base(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'program.bin').write_bytes(bytes(16))
            layout = self.boot_layout()
            store = Mock()
            store.cache.return_value = work
            spike = {'SPIKE_ROOT': directory, 'SPIKE_LIB': directory}
            with patch.dict(os.environ, spike), \
                    patch.object(program_io, 'write_reference_mask'), \
                    patch.object(program_io, 'reference_fingerprint', return_value='fingerprint'), \
                    patch.object(program_io, 'store', return_value=store), \
                    patch.object(program_io, 'execute'):
                command = program_io.reference_command(work, isa='rv32ia', layout=layout, rtl_input=True,
                                                       boot=work)
                filled = program_io.reference_command(work, isa='rv32ia', layout=layout, rtl_input=True,
                                                      boot=work, ram_image=work / 'filled.bin')
            self.assertEqual(command[1], work / 'program.bin')
            self.assertEqual(filled[1], work / 'filled.bin')
            self.assertEqual(filled[2:], command[2:])
            self.assertEqual(command[7:], [
                0x80000000, 1, 2, '--rtl-stdin', f'--rom={work / "rom.bin"}:65536:256', '--reset-pc=65536',
                f'--software-interrupt={0x40002020}:{0x40002024}'])
            self.assertEqual((work / 'rom.bin').stat().st_size, 0x100)

    def test_reference_command_requires_both_spike_paths(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'program.elf').write_bytes(bytes(28))
            layout = SimpleNamespace(software_target={'hart_count': 1}, memory={'ram_bytes': 4096})
            with patch.dict(os.environ, {'SPIKE_ROOT': directory}), \
                    patch.object(program_io, 'write_reference_mask'):
                os.environ.pop('SPIKE_LIB', None)
                with self.assertRaisesRegex(RuntimeError, 'Set SPIKE_ROOT and SPIKE_LIB'):
                    program_io.reference_command(work, isa='rv32i', layout=layout)


if __name__ == '__main__':
    unittest.main()
