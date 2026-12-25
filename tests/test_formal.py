"""Check the riscv-formal configuration that make formal writes for a core.

Run: PYTHONPATH=. python3 -m unittest tests.test_formal
"""
from pathlib import Path
from types import SimpleNamespace
import unittest

from scripts.build import formal


class FormalTests(unittest.TestCase):
    def configuration(self, isa):
        layout = SimpleNamespace(isa=isa, include_dirs=[Path('/rtl')], core={'capabilities': {'retirement_lanes': 2}},
                                 synthesis_sources=lambda hierarchy: [Path('/rtl/tile.sv')])
        return formal.configuration(layout, {'depth': {'insn': [9], 'reg': [1, 9]}}, [Path('/stand_ins')])

    def test_the_core_supplies_isa_lanes_bounds_and_stand_ins(self):
        text = self.configuration('rv32imac_zicsr_zifencei')
        self.assertIn('isa rv32imc\nnret 2\n', text)
        self.assertIn('[depth]\ninsn 9\nreg 1 9\n', text)
        self.assertIn('RISCV_FORMAL_ALTOPS', text)
        self.assertIn('-I /stand_ins -I /rtl --top rvfi_tile /rtl/tile.sv', text)

    def test_only_the_m_extension_uses_alternative_operations(self):
        self.assertNotIn('RISCV_FORMAL_ALTOPS', self.configuration('rv32ic'))

    def test_rv32e_has_no_models(self):
        with self.assertRaisesRegex(ValueError, 'no RV32E models'):
            self.configuration('rv32emc')


if __name__ == '__main__':
    unittest.main()
