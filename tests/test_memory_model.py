"""Check the multi-hart store-visibility model on synthetic retirement records.

Each test builds records in RTL retirement order for a small litmus shape and
checks that RVWMO-allowed values pass and values that the recorded ordering
forbids fail.
Run: PYTHONPATH=.:verification python3 -m unittest tests.test_memory_model
"""
import unittest

from verification.memory_model import MemoryModel
from verification.stream_compare import FIELDS

BASE = 0x1000
X = BASE + 0x40
Y = BASE + 0x80
LW = 0x00002003  # lw x0, 0(x0); the model reads only the opcode
SW = 0x00002023  # sw x0, 0(x0)
LH = 0x00001003  # lh x0, 0(x0)
SH = 0x00001023  # sh x0, 0(x0)
SB = 0x00000023  # sb x0, 0(x0)
FENCE_WW = 0x0110000f  # fence w, w
FENCE_RR = 0x0220000f  # fence r, r
AMOADD = 0x0000202f  # amoadd.w x0, x0, (x0)
LR = 0x1000202f  # lr.w x0, (x0)
SC = 0x1800202f  # sc.w x0, x0, (x0)


class Program:
    """Builds per-hart ordered records and feeds them to a MemoryModel."""

    def __init__(self, harts=2, window=0, image=bytes(0x100)):
        self.model = MemoryModel(image, BASE, harts, window=window)
        self.orders = [0] * harts

    def record(self, hart, instruction, address=0, *, read=None, write=None, mask=0xf):
        row = dict.fromkeys(FIELDS, 0)
        row.update(order=self.orders[hart], pc=0x100 + 4 * self.orders[hart], instruction=instruction)
        self.orders[hart] += 1
        if read is not None or write is not None or instruction == SC:
            row.update(memory_completed=1, memory_address=address)
        if read is not None:
            row.update(read_mask=mask, read_value=read)
        if write is not None:
            row.update(write_mask=mask, write_value=write)
        self.model(hart, tuple(row[field] for field in FIELDS))

    def load(self, hart, address, value):
        self.record(hart, LW, address, read=value)

    def store(self, hart, address, value):
        self.record(hart, SW, address, write=value)

    def finish(self):
        self.model.finish()


class MemoryModelTests(unittest.TestCase):
    def test_message_passing_needs_both_fences(self):
        for writer_fence, reader_fence in ((True, True), (True, False), (False, True)):
            with self.subTest(writer_fence=writer_fence, reader_fence=reader_fence):
                program = Program()
                program.store(0, X, 1)
                if writer_fence:
                    program.record(0, FENCE_WW)
                program.store(0, Y, 1)
                program.load(1, Y, 1)
                if reader_fence:
                    program.record(1, FENCE_RR)
                if writer_fence and reader_fence:
                    with self.assertRaisesRegex(RuntimeError, 'hart 1 .* loaded 0x00 from 0x00001040'):
                        program.load(1, X, 0)
                else:
                    program.load(1, X, 0)
                program.finish()

    def test_store_buffering_reads_initial_values(self):
        program = Program()
        program.store(0, X, 1)
        program.store(1, Y, 1)
        program.load(0, Y, 0)
        program.load(1, X, 0)
        program.finish()

    def test_coherence_orders_reads_of_one_writer(self):
        program = Program()
        program.store(0, X, 1)
        program.store(0, X, 2)
        program.load(1, X, 2)
        with self.assertRaisesRegex(RuntimeError, 'loaded 0x01'):
            program.load(1, X, 1)

    def test_a_hart_reads_its_own_store_or_a_later_one(self):
        program = Program()
        program.store(0, X, 1)
        with self.assertRaisesRegex(RuntimeError, 'hart 0 .* loaded 0x00'):
            program.load(0, X, 0)

    def test_value_without_a_store_fails(self):
        program = Program()
        with self.assertRaisesRegex(RuntimeError, 'loaded 0x07 .* last retired store there wrote 0x00'):
            program.load(1, X, 7)

    def test_diagnostic_names_the_last_store_in_retirement_order(self):
        program = Program()
        program.store(0, X, 1)
        program.store(0, X, 2)
        program.store(1, X, 3)
        with self.assertRaisesRegex(RuntimeError, 'last retired store there wrote 0x03'):
            program.load(0, X, 4)

    def test_aligned_load_cannot_tear_a_word_store_across_retirement(self):
        for future in (False, True):
            with self.subTest(future=future):
                program = Program(window=2)
                if not future:
                    program.store(0, X, 0x11223344)
                program.load(1, X, 0x11220000)
                if future:
                    program.store(0, X, 0x11223344)
                with self.assertRaisesRegex(RuntimeError, 'hart 1 .*torn.*0x11220000.*0x00001040'):
                    program.finish()

    def test_halfword_load_requires_one_possible_write_order(self):
        program = Program()
        program.record(0, SH, X + 2, write=0x11220000, mask=0xc)
        program.store(0, X, 0x33445566)
        program.record(1, LH, X + 2, read=0x11220000, mask=0xc)
        with self.assertRaisesRegex(RuntimeError, 'torn'):
            program.record(1, LH, X + 2, read=0x11440000, mask=0xc)

    def test_partial_writes_can_supply_different_lanes(self):
        program = Program(window=4)
        program.store(0, X, 0x11223344)
        program.record(0, SH, X, write=0x5566, mask=3)
        program.load(1, X, 0x11775566)
        program.record(0, SB, X + 2, write=0x00770000, mask=4)
        program.finish()

    def test_partial_write_does_not_hide_torn_unmodified_lanes(self):
        program = Program()
        program.store(0, X, 0x11223344)
        program.record(0, SB, X, write=0x55, mask=1)
        with self.assertRaisesRegex(RuntimeError, 'torn'):
            program.load(1, X, 0x11003355)

    def test_older_byte_cannot_overlay_a_newer_word_from_the_same_writer(self):
        for pending in (False, True):
            with self.subTest(pending=pending):
                program = Program(window=2)
                program.record(0, SB, X, write=0x55, mask=1)
                if not pending:
                    program.store(0, X, 0x11223344)
                program.load(1, X, 0x11223355)
                if pending:
                    program.store(0, X, 0x11223344)
                with self.assertRaisesRegex(RuntimeError, 'torn'):
                    program.finish()

    def test_overlapping_writes_can_use_a_different_matching_byte(self):
        for writer in (0, 2):
            with self.subTest(writer=writer):
                program = Program(harts=3)
                program.record(0, SB, X, write=0x55, mask=1)
                program.store(0, X, 0x11223344)
                program.record(writer, SB, X, write=0x55, mask=1)
                program.load(1, X, 0x11223355)
                program.finish()

    def test_partial_write_also_makes_the_overlapping_word_visible(self):
        program = Program()
        program.store(0, X, 0x11223344)
        program.record(0, SB, X, write=0x55, mask=1)
        with self.assertRaisesRegex(RuntimeError, 'torn'):
            program.load(1, X, 0x55)

    def test_disjoint_bytes_can_become_visible_in_either_order(self):
        program = Program()
        program.record(0, SB, X, write=0x55, mask=1)
        program.record(0, SB, X + 1, write=0x6600, mask=2)
        program.load(1, X, 0x6600)
        program.finish()

    def test_store_inside_the_window_can_precede_its_retirement(self):
        program = Program(window=4)
        program.load(1, X, 5)
        program.store(0, X, 5)
        program.finish()
        program = Program(window=1)
        program.load(1, X, 5)
        with self.assertRaisesRegex(RuntimeError, 'loaded 0x05'):
            program.store(0, Y, 1)  # The load leaves the window before the store to X arrives.
            program.store(0, X, 5)

    def test_two_atomic_writes_cannot_follow_one_store(self):
        program = Program()
        program.record(0, AMOADD, X, read=0, write=1)
        with self.assertRaisesRegex(RuntimeError, 'two atomic writes to 0x00001040 read the same store'):
            program.record(1, AMOADD, X, read=0, write=1)

    def test_atomic_increments_in_sequence_pass(self):
        program = Program()
        program.record(0, AMOADD, X, read=0, write=1)
        program.record(1, AMOADD, X, read=1, write=2)
        program.record(0, AMOADD, X, read=2, write=3)
        program.finish()

    def test_successful_sc_needs_a_current_reservation(self):
        program = Program()
        with self.assertRaisesRegex(RuntimeError, 'SC succeeded without a reservation'):
            program.record(0, SC, X, write=1)
        program = Program()
        program.record(0, LR, X, read=0)
        program.store(1, X, 2)
        program.load(0, X, 2)
        with self.assertRaisesRegex(RuntimeError, 'SC succeeded after the hart saw a newer store'):
            program.record(0, SC, X, write=1)

    def test_failed_sc_clears_the_reservation(self):
        program = Program()
        program.record(0, LR, X, read=0)
        program.record(0, SC, X)
        with self.assertRaisesRegex(RuntimeError, 'without a reservation'):
            program.record(0, SC, X, write=1)

    def test_sc_can_follow_the_reserving_harts_own_amo(self):
        program = Program()
        program.record(0, LR, X, read=0)
        program.record(0, AMOADD, X, read=0, write=1)
        program.record(0, SC, X, write=2)
        program.finish()

    def test_peer_amo_cannot_follow_a_store_inside_a_successful_lr_sc_pair(self):
        program = Program()
        program.record(0, LR, X, read=0)
        program.store(0, X, 1)
        program.record(1, AMOADD, X, read=1, write=2)
        with self.assertRaisesRegex(RuntimeError, 'two atomic writes'):
            program.record(0, SC, X, write=3)

    def test_final_ram_accepts_either_racing_store(self):
        program = Program()
        program.store(0, X, 1)
        program.store(1, X, 2)
        words = [0] * 0x40
        expected = list(words)
        expected[(X - BASE) // 4] = 2
        actual = list(words)
        actual[(X - BASE) // 4] = 1
        self.assertEqual(program.model.final_errors(actual, expected, [True] * len(words)), [])
        actual[(X - BASE) // 4] = 3
        errors = program.model.final_errors(actual, expected, [True] * len(words))
        self.assertEqual(errors, ['memory 0x00001040: RTL=0x03, racing stores wrote 0x01, 0x02'])

    def test_final_ram_matches_spike_for_ordered_stores(self):
        program = Program()
        program.store(0, X, 1)
        program.load(1, X, 1)
        program.store(1, X, 2)
        words = [0] * 0x40
        expected = list(words)
        expected[(X - BASE) // 4] = 2
        actual = list(words)
        actual[(X - BASE) // 4] = 1
        self.assertEqual(program.model.final_errors(actual, expected, [True] * len(words)),
                         ['memory 0x00001040: RTL=0x01, Spike=0x02'])
        mask = [True] * len(words)
        mask[(X - BASE) // 4] = False
        self.assertEqual(program.model.final_errors(actual, expected, mask), [])

    def test_final_ram_cannot_mix_racing_word_stores(self):
        program = Program()
        program.store(0, BASE, 0x11223344)
        program.store(1, BASE, 0x55667788)
        expected = [0x55667788]
        self.assertEqual(program.model.final_errors([0x11223344], expected, [True]), [])
        errors = program.model.final_errors([0x11227788], expected, [True])
        self.assertEqual(len(errors), 1)
        self.assertRegex(errors[0], '0x00001000.*torn.*0x11227788')
        self.assertEqual(program.model.final_errors([0x11227788], expected, [False]), [])

    def test_final_ram_can_combine_racing_stores_of_different_widths(self):
        program = Program()
        program.record(0, SH, BASE + 2, write=0x11220000, mask=0xc)
        program.store(1, BASE, 0x55667788)
        self.assertEqual(program.model.final_errors([0x11227788], [0x55667788], [True]), [])


if __name__ == '__main__':
    unittest.main()
