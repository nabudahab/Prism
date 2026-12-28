"""Check the configuration that make prove writes for a core and how it explains a failure.

Run: PYTHONPATH=. python3 -m unittest tests.test_proof
"""
import os
from pathlib import Path
import shutil
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock

from scripts.build import proof

OBJDUMP = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'objdump'
# rvfi_testbench signals of a trace: name -> bits of one lane.
FIELDS = {'valid': 1, 'insn': 32, 'trap': 1, 'intr': 1, 'pc_rdata': 32, 'pc_wdata': 32, 'rs1_addr': 5, 'rs1_rdata': 32,
          'rs2_addr': 5, 'rd_addr': 5, 'rd_wdata': 32, 'mem_addr': 32, 'mem_rmask': 4, 'mem_rdata': 32,
          'mem_wmask': 4, 'mem_wdata': 32}
# lb x3,1(x1) of a byte 80 at address 1, which the core did not sign-extend.
LOAD = {'valid': 1, 'insn': 0x00108183, 'pc_rdata': 0x80000000, 'pc_wdata': 0x80000004, 'rs1_addr': 1, 'rs1_rdata': 0,
        'rd_addr': 3, 'rd_wdata': 0x80, 'mem_rmask': 2, 'mem_rdata': 0x8000}


def write_trace(path, *lanes, **model):
    """Write a VCD trace with one cycle of retirements, lane 0 first, and the checker's spec_* values."""
    signals = [(f'rvfi_{name}', ''.join(f'{lane.get(name, 0):0{width}b}' for lane in reversed(lanes)))
               for name, width in FIELDS.items()]
    signals += [(f'spec_{name}', f'{value:b}') for name, value in model.items()]
    variables = [f'$var wire {len(bits)} s{n} {name} $end' for n, (name, bits) in enumerate(signals)]
    path.write_text('\n'.join(['$scope module rvfi_testbench $end', *variables[:len(FIELDS)],
                               '$scope module checker_inst $end', *variables[len(FIELDS):], '$upscope $end',
                               '$upscope $end', '$enddefinitions $end', '#0',
                               *(f'b{bits} s{n}' for n, (name, bits) in enumerate(signals)), '#5', '#10', '']))


class ProofTests(unittest.TestCase):
    def configuration(self, isa, cycles=9, stand_ins=None):
        layout = SimpleNamespace(isa=isa, include_dirs=[Path('/rtl')], core={'capabilities': {'retirement_lanes': 2}},
                                 synthesis_sources=lambda hierarchy: [Path('/rtl/divider.sv'), Path('/rtl/tile.sv')])
        return proof.configuration(layout, cycles, stand_ins)

    def test_the_core_supplies_isa_lanes_and_cycles(self):
        text = self.configuration('rv32iac_zicsr_zifencei')
        self.assertIn('isa rv32ic\nnret 2\n', text)
        self.assertIn('insn 9\n', text)
        self.assertIn('reg 1 9\n', text)
        self.assertIn('-I /rtl --top rvfi_tile /rtl/divider.sv /rtl/tile.sv', text)

    def test_stand_ins_replace_listed_and_included_files(self):
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / 'divider.sv').touch()
            text = self.configuration('rv32im', stand_ins=Path(directory))
        self.assertIn(f'-I {directory} -I /rtl --top rvfi_tile {directory}/divider.sv /rtl/tile.sv', text)

    def test_liveness_leaves_cycles_after_every_trigger(self):
        text = self.configuration('rv32i')
        self.assertIn('liveness 1 1 18\n', text)
        self.assertIn('RISCV_FORMAL_TRIG_CYCLE (1 + $anyconst % 6)', text)

    def test_a_multiplier_needs_stand_ins(self):
        with self.assertRaisesRegex(ValueError, 'needs proof.stand_ins'):
            self.configuration('rv32im')

    def test_cycles_fit_the_counter_of_riscv_formal(self):
        for cycles in (None, 0, 128, 9.0, True):
            with self.subTest(cycles=cycles), self.assertRaisesRegex(ValueError, 'from 1 to 127'):
                self.configuration('rv32i', cycles)

    def test_rv32e_has_no_models(self):
        with self.assertRaisesRegex(ValueError, 'no RV32E models'):
            self.configuration('rv32ec')

    def counterexample(self, *lanes, checked_lane=0, **model):
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(proof.shutil, 'which', return_value=None):
            trace = Path(directory) / 'trace.vcd'
            write_trace(trace, *lanes, **model)
            return [' '.join(line.split()) for line in proof.counterexample(trace, checked_lane)]

    def test_a_counterexample_ends_with_the_answer_of_the_model(self):
        self.assertEqual(self.counterexample(LOAD, trap=0, rd_wdata=0xffffff80), [
            '80000000 00108183 x1 = 00000000 -> x3 = 00000080; reads 00008000 at 00000000 (bytes 0010)',
            'The model expects: x3 = ffffff80; reads 00008000 at 00000000 (bytes 0010)'])

    def test_a_trap_shows_its_handler_only_where_the_core_took_it(self):
        self.assertEqual(self.counterexample({**LOAD, 'trap': 1, 'pc_wdata': 0x40}, trap=0, rd_wdata=0xffffff80)[0],
                         '80000000 00108183 x1 = 00000000 -> traps to 00000040')
        self.assertEqual(self.counterexample(LOAD, trap=1)[1], 'The model expects: a trap')
        self.assertEqual(self.counterexample({**LOAD, 'intr': 1})[0], 'An interrupt enters its handler:')

    def test_the_pc_after_the_last_address_is_zero(self):
        last = {'valid': 1, 'insn': 0x13, 'pc_rdata': 0xfffffffc}
        self.assertEqual(self.counterexample(last), ['fffffffc 00000013'])
        self.assertEqual(self.counterexample({**last, 'pc_wdata': 4}), ['fffffffc 00000013 -> jumps to 00000004'])

    def test_a_counterexample_ends_at_the_checked_lane(self):
        younger = {'valid': 1, 'insn': 0x13, 'pc_rdata': 0x80000004, 'pc_wdata': 0x80000008}
        self.assertEqual(len(self.counterexample(LOAD, younger, checked_lane=0)), 1)
        self.assertEqual(self.counterexample(LOAD, younger, checked_lane=1)[1], '80000004 00000013')
        self.assertEqual(len(self.counterexample(LOAD, younger, checked_lane=None)), 2)

    @unittest.skipUnless(shutil.which(OBJDUMP), 'RISC-V objdump unavailable')
    def test_every_encoding_a_core_can_report_has_a_text(self):
        for encoding, text in ((0x00108183, 'lb x3,1(x1)'), (0x4501, 'li x10,0'), (0, 'unimp'),
                               (0x12340001, '12340001'), (0xffffffff, 'ffffffff')):
            with self.subTest(encoding=f'{encoding:08x}'):
                self.assertEqual(proof.disassemble(encoding, 0x80000000), text)

    def test_the_tools_run_from_any_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            (root / 'checks').mkdir()
            for name in ('checks/genchecks.py', 'sby', 'yosys', 'bitwuzla'):
                (root / name).touch(mode=0o755)
            relative = Path(os.path.relpath(root))
            with mock.patch.dict(os.environ, RISCV_FORMAL=str(relative), SBY=str(relative / 'sby'), PATH=''):
                checkout, sby, environment = proof.tools()
                self.assertEqual((checkout, sby, environment['PATH']), (root, root / 'sby', f'{root}{os.pathsep}'))
                (root / 'bitwuzla').unlink()
                with self.assertRaisesRegex(ValueError, 'put bitwuzla on PATH'):
                    proof.tools()

    def test_component_tasks_require_proof_tools_but_not_instruction_models(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in ('sby', 'yosys', 'bitwuzla'):
                (root / name).touch(mode=0o755)
            with mock.patch.dict(os.environ, RISCV_FORMAL='', SBY=str(root / 'sby'), PATH=''):
                _, sby, _ = proof.tools(instructions=False)
                self.assertEqual(sby, root / 'sby')
                (root / 'yosys').unlink()
                with self.assertRaisesRegex(ValueError, 'put yosys on PATH'):
                    proof.tools(instructions=False)

    def test_component_tasks_use_generated_inputs_and_fail_on_an_unreached_cover(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / 'component.toml'
            manifest.write_text('name = "example"\n[proof]\nsby = "checks.sby"\nsoc = "fixture.toml"\n')
            (root / 'checks.sby').write_text('[files]\n{generated}/settings.vh\n')
            sby = root / 'sby'
            sby.write_text("""#!/bin/sh
if [ "$1" = --dumptasks ]; then
    printf 'bounded\nreachability\n'
else
    mkdir -p "$3"
    if [ "$5" = reachability ]; then
        echo 'Unreached cover statement: request_completed'
        echo 'FAIL 2 0' > "$3/status"
        exit 2
    fi
    echo 'PASS 0 0' > "$3/status"
fi
""")
            sby.chmod(0o755)
            first_tile = SimpleNamespace(generated=root / 'generated')
            layout = SimpleNamespace(multitile=True, tiles=[first_tile])
            with mock.patch('scripts.build.layout.Layout', return_value=layout) as compose, \
                    mock.patch.object(proof, 'tools', return_value=(None, sby, os.environ)), \
                    mock.patch('builtins.print') as report:
                with self.assertRaisesRegex(RuntimeError, '1 of 2 checks did not pass'):
                    proof.run(manifest, root / 'out', jobs=1)
                compose.assert_called_with(root / 'fixture.toml', build_root=root / 'out/layout')
                self.assertIn(str(first_tile.generated / 'settings.vh'),
                              (root / 'out/checks/component.sby').read_text())
                self.assertTrue(any('Unreached cover statement' in call.args[0] for call in report.call_args_list))
                proof.run(manifest, root / 'out', case='bounded', jobs=1)
                self.assertIn('PASS prove: 1 of 2 checks', report.call_args.args[0])

    def test_component_reruns_need_a_fresh_status_and_a_successful_exit(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            config = root / 'component.sby'
            config.touch()
            check = root / 'bounded'
            check.mkdir()
            trace = check / 'engine_0/trace.vcd'
            trace.parent.mkdir()
            trace.touch()
            sby = root / 'sby'
            sby.write_text("""#!/bin/sh
if [ -n "$RESULT" ]; then
    echo "$RESULT" > "$3/status"
fi
exit "$CODE"
""")
            sby.chmod(0o755)
            for answer, code in (('', 7), ('', 0), ('PASS', 7), ('PASS', 0)):
                with self.subTest(answer=answer, code=code):
                    (check / 'status').write_text('PASS 0 0\n')
                    env = {**os.environ, 'RESULT': answer, 'CODE': str(code)}
                    status, _, details = proof.prove(root, 'bounded', sby, env, config)
                    self.assertEqual(status, 'PASS' if answer and not code else 'ERROR')
                    if status == 'ERROR':
                        self.assertIn('Log: ', ' '.join(details))
                        self.assertNotIn('Waveform: ', ' '.join(details))

    def test_a_check_without_an_answer_is_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sby = root / 'sby'
            sby.write_text('#!/bin/sh\necho "$TEXT"\nmkdir -p reg_ch0\nprintf "$STATUS" > reg_ch0/status\n')
            sby.chmod(0o755)
            for status, text, expected, detail in (
                    ('PASS 0 1', '', 'PASS', ''), ('', 'killed', 'ERROR', 'Log: '), ('TIMEOUT 8 1', '', 'TIMEOUT', 'Log: '),
                    ('ERROR 16 1', 'base: ../rtl/alu.sv:7: ERROR: no x', 'ERROR', '  alu.sv:7: ERROR: no x   Log: '),
                    ('ERROR 16 1', 'Assumptions are unsatisfiable!', 'ERROR', 'Raise proof.cycles')):
                with self.subTest(status=status):
                    result, _, details = proof.prove(root, 'reg_ch0', sby, {**os.environ, 'STATUS': status, 'TEXT': text})
                    self.assertEqual(result, expected)
                    self.assertIn(detail, ' '.join(details))

    def test_a_manifest_that_cannot_be_proved_is_rejected(self):
        core = {'retirement_stream': True, 'test_tile': 'tile.toml', 'proof': {'cycles': 9}}
        for change, message in (({'proof': None}, r'needs a \[proof\] table'),
                                ({'retirement_stream': False}, r'needs a \[proof\] table'),
                                ({'test_tile': None}, 'needs proof.tile or test_tile'),
                                ({'proof': {'cycles': 9, 'stand_ins': 'absent'}}, 'stand_ins is not a directory')):
            with self.subTest(message=message), mock.patch.object(proof, 'Components') as components:
                components.return_value.load.return_value = {**core, **change}
                with self.assertRaisesRegex(ValueError, message):
                    proof.run(Path('/core/core.toml'), '/output')

    def test_long_checks_start_first_within_their_assigned_shard(self):
        core = {'retirement_stream': True, 'test_tile': 'tile.toml', 'proof': {'cycles': 9}}
        layout = SimpleNamespace(core={'capabilities': {'retirement_lanes': 1}})
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(proof, 'Components') as components, \
                mock.patch.multiple(proof, tools=lambda: (None, None, None), configuration=mock.DEFAULT,
                                    tile_component_layout=lambda *arguments: (layout, []),
                                    generate=lambda *arguments: Path(directory)), \
                mock.patch.object(proof, 'prove', return_value=('PASS', 0, [])) as check, mock.patch('builtins.print'):
            components.return_value.load.return_value = core
            for name in ('insn_add', 'insn_or', 'insn_sub', 'liveness', 'reg'):
                (Path(directory) / f'{name}_ch0.sby').touch()
            shards = (['reg_ch0', 'insn_add_ch0', 'insn_sub_ch0'], ['liveness_ch0', 'insn_or_ch0'])
            for first, expected in enumerate(shards, 1):
                check.reset_mock()
                proof.run(Path('/core/core.toml'), directory, jobs=1, shard=(first, 2))
                self.assertEqual([call.args[1] for call in check.call_args_list], expected)

    def test_a_shard_without_checks_does_not_pass(self):
        core = {'retirement_stream': True, 'test_tile': 'tile.toml', 'proof': {'cycles': 9}}
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(proof, 'Components') as components, \
                mock.patch.multiple(proof, tools=lambda: (None, None, None), configuration=mock.DEFAULT,
                                    tile_component_layout=lambda *arguments: (None, []),
                                    generate=lambda *arguments: Path(directory)):
            components.return_value.load.return_value = core
            with self.assertRaisesRegex(ValueError, 'shard 1/1 holds none of the 0 checks'):
                proof.run(Path('/core/core.toml'), directory)
            (Path(directory) / 'reg_ch0.sby').touch()
            with self.assertRaisesRegex(ValueError, 'shard 2/2 holds none of the 1 checks'):
                proof.run(Path('/core/core.toml'), directory, shard=(2, 2))


if __name__ == '__main__':
    unittest.main()
