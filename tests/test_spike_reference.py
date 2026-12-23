"""Check Spike retirement records, RTL-order multi-hart replay, ROM boot and
reservation invalidation across hart switches.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_spike_reference
SPIKE_ROOT and SPIKE_LIB select an already built reference; CROSS_COMPILE selects GCC.
"""
import csv
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from verification import program_io
from tests.soc_inputs import fixture_path
from tests.test_program_inputs import prepare_ram_edge
from verification.stream_compare import FIELDS

HART_COLUMNS = ('hart',) + FIELDS

ISA = 'rv32ia_zicsr_zifencei'
SPIKE = (unittest.skipUnless(os.environ.get('SPIKE_ROOT') and os.environ.get('SPIKE_LIB'), 'built Spike not selected'),
         unittest.skipUnless(shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                             'RISC-V GCC unavailable'))


def lui(register, address):
    return ((address + 0x800) & 0xfffff000) | (register << 7) | 0x37


def jalr(register, address):
    return ((address & 0xfff) << 20) | (register << 15) | 0x67


@unittest.skipUnless(os.environ.get('SPIKE_ROOT') and os.environ.get('SPIKE_LIB'),
                     'built Spike not selected')
@unittest.skipUnless(shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                     'RISC-V GCC unavailable')
class SpikeTrapObservationTests(unittest.TestCase):
    """Check the adapter's distinction between retired instructions and trap entries."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='prism-spike-observer-')
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.layout = program_io.Layout(fixture_path('scalar'), build_root=self.directory / 'layout')
        environment = patch.dict(os.environ, PRISM_VERIFY_ROOT=str(self.directory / 'cache'))
        environment.start()
        self.addCleanup(environment.stop)

    def observe(self, source, *, isa=None, march=None, rtl=None, error=None):
        program = self.directory / 'program.asm'
        program.write_text(source)
        work = self.directory / 'run'
        program_io.prepare_program(program, work, fixture_isa=march, layout=self.layout)
        trace = work / 'spike.csv'
        command = program_io.reference_command(work, 100, isa, trace=trace, rtl_input=rtl is not None, layout=self.layout)
        records = None if rtl is None else ''.join(
            ','.join(f'{row.get(field, 0):x}' for field in FIELDS) + '\n' for row in rtl)
        result = subprocess.run(list(map(str, command)), input=records, capture_output=True, text=True, timeout=30)
        if error:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn(error, result.stderr)
            return []
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        with trace.open() as stream:
            rows = [{key: int(value, 16) for key, value in row.items()}
                    for row in csv.DictReader(stream)]
        self.assertEqual([row['order'] for row in rows], list(range(len(rows))))
        self.assertEqual(rows[-1]['halt'], 1)
        return rows

    def test_ram_edge_faults_at_the_installed_capacity(self):
        root = self.directory / 'edge'
        root.mkdir()
        layout, work, _, size = prepare_ram_edge(self, root)
        program_io.run_reference(work, 30, layout=layout)
        final = (work / 'spike.hex').read_text().splitlines()
        self.assertEqual(len(final), size // 4)
        self.assertEqual([int(word, 16) for word in final[-2:]], [5, 42])  # load access fault, stored word

    def test_minstret_write_with_trap_pc_and_counter_values_retires(self):
        for increment in (1, 2):
            with self.subTest(increment=increment):
                rows = self.observe(f'''
    la t0, target
    csrw mepc, t0
    addi t0, t0, 4
    csrw mtvec, t0
    csrr t1, minstret
    addi t1, t1, {increment}
target:
    csrw minstret, t1
    wfi
''')
                writes = [row for row in rows if row['instruction'] >> 20 == 0xb02
                          and (row['instruction'] >> 12) & 7 == 1]
                self.assertEqual(len(writes), 1, rows)
                self.assertEqual(len(rows), 9)

    def test_jump_with_trap_pc_and_inhibited_counter_retires(self):
        rows = self.observe('''
    la t0, target
    csrw mepc, t0
    addi t0, t0, 4
    csrw mtvec, t0
    csrwi mcountinhibit, 4
target:
    jal x0, after
after:
    wfi
''', isa='rv32im_zicsr_zifencei_zicntr')
        self.assertEqual(sum(row['instruction'] & 0x7f == 0x6f for row in rows), 1)
        self.assertEqual(len(rows), 8)

    def test_trap_record_and_handler_observe_the_same_state(self):
        rows = self.observe('''
    la t0, handler
    csrw mtvec, t0
    ecall
handler:
    csrr t1, mepc
    csrr t2, mcause
    csrwi mie, 0
    wfi
''')
        ecall_pc = self.layout.memory['ram_base'] + 12
        trap = {key: 0 for key in rows[0]}
        trap.update(order=3, pc=ecall_pc, instruction=0x00000073, pc_after=ecall_pc + 4, trap=1, cause=11) # ecall
        self.assertEqual([row for row in rows if row['trap']], [trap])
        self.assertTrue(any(row['rd'] == 6 and row['rd_value'] == ecall_pc for row in rows))
        self.assertTrue(any(row['rd'] == 7 and row['rd_value'] == 11 for row in rows))
        self.assertEqual(len(rows), 8)

    def test_compressed_instruction_records_its_parcel(self):
        isa = 'rv32ic_zicsr_zifencei'
        rows = self.observe('''
    .option rvc
    c.li t0, 5
    addi t1, t0, 1
    csrwi mie, 0
    wfi
''', isa=isa, march=isa)
        compressed = [row for row in rows if row['instruction'] == 0x4295] # c.li t0, 5
        self.assertEqual(len(compressed), 1, rows)
        self.assertEqual(compressed[0]['pc_after'], compressed[0]['pc'] + 2)
        following = rows[rows.index(compressed[0]) + 1]
        self.assertEqual(following['pc'], compressed[0]['pc'] + 2)
        self.assertEqual(following['instruction'], 0x00128313) # addi t1, t0, 1
        self.assertEqual(following['rd_value'], 6)

    def test_trap_without_handler_fails(self):
        self.observe('ecall\n', error='Spike trapped at PC')

    def test_timing_csr_and_subword_mmio_inputs_feed_later_instructions(self):
        source = '''
    lui t0, 0x40000
    lb a0, 3(t0)
    slli a1, a0, 1
    rdcycle a2
    addi a3, a2, 1
    rdinstret a4
    sb a0, 2(t0)
    wfi
'''
        encodings = (
            0x400002b7, # lui t0,0x40000
            0x00328503, # lb a0,3(t0)
            0x00151593, # slli a1,a0,1
            0xc0002673, # csrrs a2,cycle,x0
            0x00160693, # addi a3,a2,1
            0xc0202773, # csrrs a4,instret,x0
            0x00a28123, # sb a0,2(t0)
            0x10500073, # wfi
        )
        base = self.layout.memory['ram_base']
        rtl = [dict(order=i, pc=base + 4 * i, instruction=opcode) for i, opcode in enumerate(encodings)]
        rtl[1].update(memory_completed=1, memory_address=0x40000003, read_mask=8, read_value=0x80000000)
        rtl[3].update(rd_write=1, rd=12, rd_value=0xfedcba98)
        rtl[5].update(rd_write=1, rd=14, rd_value=0xBAD)
        rtl[6].update(memory_completed=1, memory_address=0x40000002, write_mask=4, write_value=0xcc0000)
        observed = self.observe(source, rtl=rtl)
        self.assertEqual((observed[1]['read_value'], observed[1]['rd_value']), (0x80000000, 0xffffff80))
        self.assertEqual(observed[2]['rd_value'], 0xffffff00)
        self.assertEqual(observed[3]['rd_value'], 0xfedcba98)
        self.assertEqual(observed[4]['rd_value'], 0xfedcba99)
        self.assertEqual(observed[5]['rd_value'], 5)
        self.assertEqual((observed[6]['write_mask'], observed[6]['write_value']), (4, 0x800000))

        rtl[1]['read_mask'] = 4
        self.observe(source, rtl=rtl, error='MMIO load has no matching RTL memory effect at order 1')
        rtl[1]['pc'] = 0
        self.observe(source, rtl=rtl, error='RTL PC or instruction differs before Spike step at order 1')

    def test_timing_dependent_programs_need_input_records(self):
        self.observe('rdcycle a0\nwfi\n', error='Timing-dependent CSR read requires an RTL input record at order 0')
        self.observe('lui t0, 0x40000\nlw a0, 0(t0)\nwfi\n', error='MMIO access requires an RTL input record')

    def test_interrupt_replay_resumes_wfi_and_checks_the_enable(self):
        source = '''
    la t0, handler
    csrw mtvec, t0
    li t1, 8
    csrw mie, t1
    csrsi mstatus, 8
    wfi
    wfi
handler:
    csrwi mie, 0
    mret
'''
        encodings = (
            0x00000297, # auipc t0,0
            0x02028293, # addi t0,t0,32
            0x30529073, # csrw mtvec,t0
            0x00800313, # li t1,8
            0x30431073, # csrw mie,t1
            0x30046073, # csrsi mstatus,8
            0x10500073, # wfi
        )
        base = self.layout.memory['ram_base']
        rtl = [dict(order=i, pc=base + 4 * i, instruction=opcode) for i, opcode in enumerate(encodings)]
        rtl.extend([
            dict(order=7, pc=base + 28, trap=1, cause=0x80000003),
            dict(order=8, pc=base + 32, instruction=0x30405073), # csrwi mie,0
            dict(order=9, pc=base + 36, instruction=0x30200073), # mret
            dict(order=10, pc=base + 28, instruction=0x10500073), # wfi
        ])
        observed = self.observe(source, rtl=rtl)
        self.assertEqual([row['pc_after'] - base for row in observed[6:10]], [28, 32, 36, 28])
        self.assertEqual((observed[7]['trap'], observed[7]['cause']), (1, 0x80000003))
        rtl[7]['cause'] = 0x80000007
        self.observe(source, rtl=rtl, error='Spike did not take the RTL interrupt at order 7')

    def test_amo_records_the_word_it_reads(self):
        isa = 'rv32ia_zicsr_zifencei'
        rows = self.observe('''
    li t0, PRISM_RAM_BASE + 0x1000
    li t1, 5
    sw t1, 0(t0)
    li t2, 3
    amoadd.w t3, t2, (t0)
    amoswap.w zero, t1, (t0)
    csrwi mie, 0
    wfi
''', isa=isa, march=isa)
        amos = [row for row in rows if row['instruction'] & 0x7f == 0x2f]
        self.assertEqual(len(amos), 2, rows)
        add, swap = amos
        self.assertEqual((add['rd_value'], add['read_value'], add['write_value']), (5, 5, 8))
        address = self.layout.memory['ram_base'] + 0x1000
        self.assertEqual((add['read_mask'], add['write_mask'], add['memory_address']), (0xf, 0xf, address))
        self.assertEqual((swap['rd_write'], swap['read_value'], swap['write_value']), (0, 8, 5))

    def test_hart_switch_clears_a_reservation_before_peer_store(self):
        program = self.directory / 'program.asm'
        program.write_text('''
    csrr t0, mhartid
    li t1, PRISM_RAM_BASE + 0x1000
    bnez t0, peer
    lr.w t2, (t1)
    li t2, 1
    sw t2, 4(t1)
wait_for_store:
    lw t2, 8(t1)
    beqz t2, wait_for_store
    li t2, 3
    sc.w t3, t2, (t1)
    sw t3, 12(t1)
    wfi
peer:
    lw t2, 4(t1)
    beqz t2, peer
    li t2, 2
    sw t2, 0(t1)
    sw t2, 8(t1)
    wfi
''')
        work = self.directory / 'run'
        isa = 'rv32ia_zicsr_zifencei'
        program_io.prepare_program(program, work, fixture_isa=isa, layout=self.layout)
        layout = SimpleNamespace(memory=self.layout.memory, software_target={'hart_count': 2})
        trace = work / 'spike.csv'
        command = program_io.reference_command(work, 2000, isa, trace=trace, layout=layout)
        result = subprocess.run(list(map(str, command)), capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        with trace.open() as stream:
            rows = csv.DictReader(stream)
            self.assertIn('order', rows.fieldnames)
            self.assertEqual(list(rows), [])
        words = (work / 'spike.hex').read_text().splitlines()
        target = 0x1000 // 4
        self.assertEqual(int(words[target], 16), 2)
        self.assertNotEqual(int(words[target + 3], 16), 0)

    def test_replay_takes_shared_load_values_and_sc_outcomes_from_rtl(self):
        # Hart 0 stores 7, then LR/SC; hart 1 loads the word after the store
        # retires. The RTL rows say hart 1 still read 0 and the SC failed.
        program = self.directory / 'program.asm'
        program.write_text('''
    csrr t0, mhartid
    li t1, PRISM_RAM_BASE + 0x1000
    bnez t0, peer
    li t2, 7
    sw t2, 0(t1)
    lr.w t3, (t1)
    sc.w t4, t2, (t1)
    wfi
.global peer
peer:
    lw t2, 0(t1)
    wfi
''')
        work = self.directory / 'run'
        isa = 'rv32ia_zicsr_zifencei'
        program_io.prepare_program(program, work, fixture_isa=isa, layout=self.layout)
        base = self.layout.memory['ram_base']
        image = (work / 'program.bin').read_bytes()
        symbols = subprocess.check_output([os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'nm',
                                           str(work / 'program.elf')], text=True)
        peer = next(int(line.split()[0], 16) for line in symbols.splitlines() if line.endswith(' peer'))

        def rows(hart, pcs):
            return [{'hart': hart, 'order': order, 'pc': pc,
                     'instruction': int.from_bytes(image[pc - base:pc - base + 4], 'little')}
                    for order, pc in enumerate(pcs)]

        # Hart 0 runs straight to the WFI before peer; five instructions
        # follow bnez there. Hart 1 takes bnez to peer.
        straight = [base + 4 * i for i in range((peer - base) // 4)]
        address = base + 0x1000
        hart0 = rows(0, straight)
        hart1 = rows(1, straight[:-5] + [peer, peer + 4])
        lr, sc = hart0[-3], hart0[-2]
        lr.update(memory_completed=1, memory_address=address, read_mask=0xf, read_value=7)
        load = hart1[-2]
        load.update(memory_completed=1, memory_address=address, read_mask=0xf, read_value=0)
        layout = SimpleNamespace(memory=self.layout.memory, software_target={'hart_count': 2})
        columns = ('hart',) + FIELDS
        for sc_succeeds in (False, True):
            with self.subTest(sc_succeeds=sc_succeeds):
                sc.update(memory_completed=1, memory_address=address, write_mask=0xf * sc_succeeds,
                          write_value=7 * sc_succeeds)
                if sc_succeeds:
                    lr['instruction'] = 0x00000013  # nop replaces lr.w, leaving no reservation
                ordered = hart0 + hart1
                records = ''.join(','.join(f'{row.get(field, 0):x}' for field in columns) + '\n' for row in ordered)
                trace = work / 'spike.csv'
                command = program_io.reference_command(work, 100, isa, trace=trace, layout=layout, rtl_input=True)
                if sc_succeeds:
                    # The replayed nop must match the image, so patch it into the image instead.
                    patched = bytearray((work / 'program.bin').read_bytes())
                    patched[lr['pc'] - base:lr['pc'] - base + 4] = (0x13).to_bytes(4, 'little')
                    (work / 'program.bin').write_bytes(patched)
                result = subprocess.run(list(map(str, command)), input=records, capture_output=True,
                                        text=True, timeout=30)
                if sc_succeeds:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn('RTL SC succeeded without a reservation', result.stderr)
                    continue
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                with trace.open() as stream:
                    spike = [{key: int(value, 16) for key, value in row.items()} for row in csv.DictReader(stream)]
                self.assertEqual([(row['hart'], row['order']) for row in spike],
                                 [(row['hart'], row['order']) for row in ordered])
                replayed = spike[len(hart0) + len(hart1) - 2]
                self.assertEqual((replayed['read_value'], replayed['rd_value']), (0, 0))
                replayed_sc = spike[len(hart0) - 2]
                self.assertEqual((replayed_sc['write_mask'], replayed_sc['rd_value']), (0, 1))
                self.assertTrue(all(row['halt'] for row in (spike[len(hart0) - 1], spike[-1])))
                words = (work / 'spike.hex').read_text().splitlines()
                self.assertEqual(int(words[0x1000 // 4], 16), 7)

    def test_per_hart_isas_construct_distinct_misa_per_hart(self):
        program = self.directory / 'program.asm'
        program.write_text('''
    csrr t0, mhartid
    csrr t1, misa
    li t2, PRISM_RAM_BASE + 0x1000
    slli t0, t0, 2
    add t2, t2, t0
    sw t1, 0(t2)
    wfi
''')
        work = self.directory / 'run'
        program_io.prepare_program(program, work, fixture_isa='rv32i_zicsr_zifencei', layout=self.layout)
        layout = SimpleNamespace(memory=self.layout.memory, software_target={'hart_count': 2})
        trace = work / 'spike.csv'
        command = program_io.reference_command(
            work, 200, 'rv32im_zicsr_zifencei,rv32i_zicsr_zifencei', trace=trace, layout=layout
        )
        result = subprocess.run(list(map(str, command)), capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        words = (work / 'spike.hex').read_text().splitlines()
        misa0 = int(words[0x1000 // 4], 16)
        misa1 = int(words[0x1000 // 4 + 1], 16)
        self.assertNotEqual(misa0 & (1 << 12), 0)  # M bit on hart 0
        self.assertEqual(misa1 & (1 << 12), 0)     # no M bit on hart 1

        bad = program_io.reference_command(
            work, 200, 'rv32im_zicsr,rv32i_zicsr,rv32i_zicsr', trace=trace, layout=layout
        )
        failed = subprocess.run(list(map(str, bad)), capture_output=True, text=True, timeout=30)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn('Per-hart ISA list length must equal hart_count', failed.stderr)


if __name__ == '__main__':
    unittest.main()


@SPIKE[0]
@SPIKE[1]
class SpikeSoftwareInterruptTests(unittest.TestCase):
    """Check software-interrupt validation against MSIP set stores on two harts."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='prism-spike-msip-')
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.layout = program_io.Layout(fixture_path('scalar'), build_root=self.directory / 'layout')
        environment = patch.dict(os.environ, PRISM_VERIFY_ROOT=str(self.directory / 'cache'))
        environment.start()
        self.addCleanup(environment.stop)
        self.base = self.layout.memory['ram_base']

    def assemble(self, source):
        program = self.directory / 'program.asm'
        program.write_text(source)
        self.work = self.directory / 'run'
        program_io.prepare_program(program, self.work, fixture_isa=ISA, layout=self.layout)
        image = (self.work / 'program.bin').read_bytes()
        self.words = [int.from_bytes(image[i:i + 4], 'little') for i in range(0, len(image), 4)]

    def row(self, hart, index, **fields):
        return dict(hart=hart, pc=self.base + 4 * index, instruction=self.words[index], **fields)

    def replay(self, rtl, *, options=(), error=None):
        orders = {}
        for row in rtl:
            row['order'] = orders.get(row['hart'], 0)
            orders[row['hart']] = row['order'] + 1
        layout = SimpleNamespace(memory=self.layout.memory, software_target={'hart_count': 2})
        trace = self.work / 'spike.csv'
        command = program_io.reference_command(self.work, 1000, ISA, trace=trace, layout=layout, rtl_input=True)
        records = ''.join(','.join(f'{row.get(field, 0):x}' for field in HART_COLUMNS) + '\n' for row in rtl)
        result = subprocess.run([*map(str, command), *options], input=records, capture_output=True, text=True,
                                timeout=30)
        if error:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn(error, result.stderr)
            return None
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        with trace.open() as stream:
            reader = csv.DictReader(stream)
            self.assertEqual(tuple(reader.fieldnames), HART_COLUMNS)
            rows = [{key: int(value, 16) for key, value in row.items()} for row in reader]
        self.assertEqual([(row['hart'], row['order']) for row in rows],
                         [(row['hart'], row['order']) for row in rtl])
        return rows

    def test_a_software_interrupt_needs_a_matching_msip_set(self):
        mmio = self.layout.memory['mmio']['base']
        set_address = mmio + 0x20
        option = f'--software-interrupt={set_address}:{mmio + 0x24}'

        def build(bits):
            self.assemble(f"""
    csrr t0, mhartid
pc_handler:
    auipc t2, %pcrel_hi(handler)
    addi t2, t2, %pcrel_lo(pc_handler)
    csrw mtvec, t2
    bnez t0, peer
    lui t1, %hi({set_address})
    addi t1, t1, %lo({set_address})
    addi t3, zero, {bits}
    sw t3, 0(t1)
    csrwi mie, 0
    wfi
peer:
    csrwi mie, 8
    csrsi mstatus, 8
    wfi
    wfi
handler:
    csrwi mie, 0
    wfi
""")
            hart0 = [self.row(0, index) for index in range(9)]
            hart0[8].update(memory_completed=1, memory_address=set_address, write_mask=0xf, write_value=bits)
            hart0 += [self.row(0, 9), self.row(0, 10)]
            hart1 = [self.row(1, index) for index in (0, 1, 2, 3, 4, 11, 12, 13)]
            hart1 += [dict(hart=1, pc=self.base + 4 * 14, trap=1, cause=0x80000003), self.row(1, 15), self.row(1, 16)]
            return hart0, hart1

        hart0, hart1 = build(2)
        rows = self.replay(hart0 + hart1, options=[option])
        trap = next(row for row in rows if row['trap'])
        self.assertEqual((trap['hart'], trap['cause'], trap['pc_after']), (1, 0x80000003, self.base + 4 * 15))
        # The MMIO store retires after its write completes, so the wakeup may come first.
        self.replay(hart1 + hart0, options=[option])
        # A software interrupt whose MSIP set never targets that hart fails.
        hart0, hart1 = build(1)
        self.replay(hart1 + hart0, options=[option],
                    error='Software interrupt without a matching MSIP set at hart 1 order 8')


@SPIKE[0]
@SPIKE[1]
class SpikeRomTests(unittest.TestCase):
    """Boot one hart from a restart-patched ROM image and fault a store to ROM."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='prism-spike-rom-')
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.layout = program_io.Layout(fixture_path('scalar'), build_root=self.directory / 'layout')
        environment = patch.dict(os.environ, PRISM_VERIFY_ROOT=str(self.directory / 'cache'))
        environment.start()
        self.addCleanup(environment.stop)

    def test_the_restart_patch_enters_ram_and_rom_stores_fault(self):
        rom = self.layout.memory['rom_base']
        ram = self.layout.memory['ram_base']
        boot = self.directory / 'boot'
        boot.mkdir()
        # The patch replaces the two words at the ROM base; restart code at
        # +0x40 jumps to the RAM base: lui t0, %hi(ram); jalr x0, %lo(ram)(t0).
        words = [0x0000006f] * 16 + [lui(5, ram), jalr(5, ram)] # j . (reset entry, replaced by the patch)
        (boot / 'program.bin').write_bytes(b''.join(word.to_bytes(4, 'little') for word in words))
        program = self.directory / 'program.asm'
        program.write_text("""
    la t0, handler
    csrw mtvec, t0
    lui t1, %hi(PRISM_BOOT_ROM_BASE + 0x40)
    sw zero, %lo(PRISM_BOOT_ROM_BASE + 0x40)(t1)
handler:
    csrr t2, mcause
    csrwi mie, 0
    wfi
""")
        work = self.directory / 'run'
        program_io.prepare_program(program, work, layout=self.layout)
        trace = work / 'spike.csv'
        command = program_io.reference_command(work, 100, trace=trace, layout=self.layout, boot=boot)
        self.assertIn(f'--reset-pc={rom}', command)
        result = subprocess.run(list(map(str, command)), capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        with trace.open() as stream:
            rows = [{key: int(value, 16) for key, value in row.items()} for row in csv.DictReader(stream)]
        restart = rom + 0x40
        self.assertEqual([(row['pc'], row['instruction'], row['pc_after']) for row in rows[:4]], [
            (rom, lui(5, restart), rom + 4), (rom + 4, jalr(5, restart), restart),
            (restart, lui(5, ram), restart + 4), (restart + 4, jalr(5, ram), ram)])
        trap = next(row for row in rows if row['trap'])
        self.assertEqual((trap['cause'], trap['pc']), (7, ram + 16)) # store access fault at the sw
        self.assertTrue(any(row['rd'] == 7 and row['rd_value'] == 7 for row in rows))
        self.assertEqual(rows[-1]['halt'], 1)
        self.assertEqual((work / 'rom.bin').stat().st_size, self.layout.memory['rom_bytes'])
