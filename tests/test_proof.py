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
FIELDS = {'valid': 1, 'insn': 32, 'trap': 1, 'pc_rdata': 32, 'pc_wdata': 32, 'rs1_addr': 5, 'rs1_rdata': 32,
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
    def configuration(self, isa, cycles=9, stand_ins=Path('/stand_ins')):
        layout = SimpleNamespace(isa=isa, include_dirs=[Path('/rtl')], core={'capabilities': {'retirement_lanes': 2}},
                                 synthesis_sources=lambda hierarchy: [Path('/rtl/tile.sv')])
        return proof.configuration(layout, cycles, stand_ins)

    def test_the_core_supplies_isa_lanes_cycles_and_stand_ins(self):
        text = self.configuration('rv32imac_zicsr_zifencei')
        self.assertIn('isa rv32imc\nnret 2\n', text)
        self.assertIn('insn 9\n', text)
        self.assertIn('reg 1 9\n', text)
        self.assertIn('-I /stand_ins -I /rtl --top rvfi_tile /rtl/tile.sv', text)

    def test_unique_and_liveness_leave_cycles_after_every_trigger(self):
        text = self.configuration('rv32i', cycles=9, stand_ins=None)
        self.assertIn('unique 1 1 9\nliveness 1 1 18\n', text)
        self.assertEqual(text.count('RISCV_FORMAL_TRIG_CYCLE (1 + $anyconst % 6)'), 2)

    def test_a_multiplier_needs_stand_ins(self):
        with self.assertRaisesRegex(ValueError, 'needs proof.stand_ins'):
            self.configuration('rv32im', stand_ins=None)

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

    def test_a_counterexample_ends_at_the_checked_lane(self):
        younger = {'valid': 1, 'insn': 0x13, 'pc_rdata': 0x80000004, 'pc_wdata': 0x80000008}
        self.assertEqual(len(self.counterexample(LOAD, younger, checked_lane=0)), 1)
        self.assertEqual(self.counterexample(LOAD, younger, checked_lane=1)[1], '80000004 00000013')

    @unittest.skipUnless(shutil.which(OBJDUMP), 'RISC-V objdump unavailable')
    def test_every_encoding_a_core_can_report_has_a_text(self):
        for encoding, text in ((0x00108183, 'lb x3,1(x1)'), (0x4501, 'li x10,0'), (0, 'unimp'),
                               (0x12340001, '12340001'), (0xffffffff, 'ffffffff')):
            with self.subTest(encoding=f'{encoding:08x}'):
                self.assertEqual(proof.disassemble(encoding, 0x80000000), text)

    def test_a_manifest_that_cannot_be_proved_is_rejected(self):
        core = {'retirement_stream': True, 'test_tile': 'tile.toml', 'proof': {'cycles': 9}}
        for change, message in (({'proof': None}, 'needs a core with a'), ({'retirement_stream': False}, 'needs a core'),
                                ({'test_tile': None}, 'needs proof.tile or test_tile'),
                                ({'proof': {'cycles': 9, 'stand_ins': 'absent'}}, 'stand_ins is not a directory')):
            with self.subTest(message=message), mock.patch.object(proof, 'Components') as components:
                components.return_value.load.return_value = {**core, **change}
                with self.assertRaisesRegex(ValueError, message):
                    proof.run(Path('/core/core.toml'), '/output')


if __name__ == '__main__':
    unittest.main()
