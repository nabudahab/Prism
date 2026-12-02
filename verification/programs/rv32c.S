// Flat-memory C-extension program for Spike comparison at the core and tile
// boundaries. It uses x0-x15 only, so it also runs under E. Each 16-bit form
// appears with 32-bit instructions that start in the upper half of a word,
// cross an 8-byte line or are reached by a jump. Branches, jumps and MRET
// target 2-byte-aligned addresses. Data starts at RAM offset 0x1000; the handler counts
// traps in s1 and resumes after the trapping instruction, whatever its length.
// The assembler compresses eligible instructions; the 32-bit ones below use
// operands that have no 16-bit form.
    .option rvc
    la t0, handler
    csrw mtvec, t0
    li s0, PRISM_RAM_BASE + 0x1000
    li sp, PRISM_RAM_BASE + 0x1800
    c.li s1, 0

// Register and immediate forms. Each 32-bit addi/xori that follows an odd
// number of 16-bit instructions starts in the upper half of a word.
    c.li a0, -32
    addi a1, a0, 63
    c.addi a0, 7
    c.addi16sp sp, -64
    xori a2, a1, 0x5a5
    c.addi4spn a2, sp, 16
    c.lui a3, 0x1f
    c.lui a4, 0xfffe0
    c.slli a3, 3
    addi a5, a3, -9
    c.srli a3, 2
    c.srai a4, 5
    c.andi a0, -2
    c.mv a5, a0
    c.add a5, a1
    c.sub a5, a2
    c.xor a5, a3
    c.or a5, a4
    c.and a5, a1
    c.nop
    sltiu a1, a5, 7

// Loads and stores in both register forms, and 32-bit ones straddling words.
    c.sw a5, 0(s0)
    c.lw a1, 0(s0)
    c.swsp a4, 12(sp)
    sw t1, 4(s0)
    c.lwsp a2, 12(sp)
    lw t2, 4(s0)
    c.addi16sp sp, 64

// A 32-bit instruction at offset 6 of an 8-byte line crosses into the next
// I-cache line; another follows at offset 2 of that line.
    .balign 8
    c.nop
    c.nop
    c.nop
    addi a0, a0, 291
    xori a1, a0, -1
    c.nop

// Calls and returns: c.jal links pc+2, c.jalr links through a register, and
// a 32-bit jalr targets a 2-byte-aligned address.
    c.jal leaf
    c.addi a1, 1
    la t0, leaf
    c.jalr t0
    jalr ra, 2(t0)
    c.mv t1, a0

// Backward compressed and 32-bit branches train the predictor; forward ones
// skip a 2-byte or 4-byte slot.
    c.li a5, 6
1:
    c.addi a5, -1
    addi a4, a4, 33
    c.bnez a5, 1b
    li a5, 5
2:
    c.addi a5, -1
    bltu zero, a5, 2b
    c.beqz a5, 3f
    c.li a3, 13
3:
    c.bnez a5, 4f
    bgeu zero, a5, 4f
    c.li a3, 14
4:
    c.j 5f
    c.li a3, 15
    c.nop
5:
    xori a3, a3, 0x1f

// A jump to a 32-bit instruction in the upper half of a word.
    j straddle_target
    c.nop
    .balign 4
    c.nop
straddle_target:
    addi a2, a2, 77
    c.nop

// Traps: c.ebreak, the reserved all-zero parcel, a 32-bit illegal word and
// ECALL. The handler steps mepc by each instruction's length.
    c.ebreak
    .2byte 0x0000
    .4byte 0x0000000b
    ecall
    c.nop
    sw s1, 8(s0)
    sw a5, 12(s0)

    csrwi mie, 0
    wfi

// Returns pc+2 into ra's caller after a 16-bit body.
leaf:
    c.addi a0, 5
    c.jr ra

// MTVEC needs a 4-byte-aligned handler.
    .balign 4
// MTVAL after a breakpoint is zero or the PC, depending on the hart, so the
// handler reads it only for the other causes.
handler:
    csrr t1, mepc
    csrr t2, mcause
    addi t2, t2, -3
    beqz t2, 7f
    csrr a4, mtval
7:
    lhu t2, 0(t1)
    andi t2, t2, 3
    c.addi t1, 2
    addi t2, t2, -3
    bnez t2, 6f
    c.addi t1, 2
6:
    csrw mepc, t1
    c.addi s1, 1
    mret
