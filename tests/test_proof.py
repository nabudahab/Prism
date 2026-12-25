"""Check the configuration that make prove writes for a core and how it explains a failure.

Run: PYTHONPATH=. python3 -m unittest tests.test_proof
"""
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock

from scripts.build import proof

# One cycle of a trace: a load of byte 1 that the core did not sign-extend.
TRACE = """$scope module rvfi_testbench $end
$var wire 1 a rvfi_valid $end
$var wire 32 b rvfi_insn $end
$var wire 1 c rvfi_trap $end
$var wire 32 d rvfi_pc_rdata $end
$var wire 32 e rvfi_pc_wdata $end
$var wire 5 f rvfi_rd_addr $end
$var wire 5 o rvfi_rs1_addr $end
$var wire 32 p rvfi_rs1_rdata $end
$var wire 5 q rvfi_rs2_addr $end
$var wire 32 g rvfi_rd_wdata $end
$var wire 32 h rvfi_mem_addr $end
$var wire 4 i rvfi_mem_rmask $end
$var wire 32 j rvfi_mem_rdata $end
$var wire 4 k rvfi_mem_wmask $end
$var wire 32 l rvfi_mem_wdata $end
$scope module checker_inst $end
$var wire 32 m spec_rd_wdata $end
$var wire 1 c spec_trap $end
$upscope $end
$scope module wrapper $end
$var wire 1 n rvfi_valid $end
$upscope $end
$upscope $end
$enddefinitions $end
#0
b0 a
b0 n
#5
b1 a
b00000000000100001000000110000011 b
b00001 o
b00000000000000000000000000000000 p
b00000 q
b0 c
b10000000000000000000000000000000 d
b10000000000000000000000000000100 e
b00011 f
b00000000000000000000000010000000 g
b00000000000000000000000000000000 h
b0010 i
b00000000000000001000000000000000 j
b0000 k
b00000000000000000000000000000000 l
b11111111111111111111111110000000 m
#10
"""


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

    def test_a_counterexample_lists_the_program_and_the_answer_of_the_model(self):
        with tempfile.NamedTemporaryFile('w') as trace, mock.patch.object(proof.shutil, 'which', return_value=None):
            trace.write(TRACE)
            trace.flush()
            instruction, answer = proof.counterexample(Path(trace.name), checked_lane=0)
        self.assertEqual(' '.join(instruction.split()),
                         '80000000 00108183 x1 = 00000000 -> x3 = 00000080; reads 00008000 at 00000000 (bytes 0010)')
        self.assertEqual(answer, '  The model expects: x3 = ffffff80; reads 00008000 at 00000000 (bytes 0010)')


if __name__ == '__main__':
    unittest.main()
