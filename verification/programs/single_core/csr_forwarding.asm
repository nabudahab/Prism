# CSR reads observe the last write and its architectural mask.
#include "csr_checks.inc"
    li s0, PRISM_RAM_BASE + 0x4000
    .balign 8
    csrrwi t0, mscratch, 1
    csrrsi t1, mscratch, 2
    csrrci t2, mscratch, 1
    csrrs a3, mscratch, x0
    check_value t0, 0, 0
    check_value t1, 1, 4
    check_value t2, 3, 8
    check_value a3, 2, 12

    # The read must see 17 after three writes to the same CSR.
    .balign 8
    csrrwi x0, mscratch, 5
    csrrwi x0, mscratch, 9
    csrrwi x0, mscratch, 17
    csrrs t0, mscratch, x0
    check_value t0, 17, 16

    # Two intervening NOPs leave the architectural value intact.
    csrrwi x0, mscratch, 23
    nop
    nop
    csrrs t0, mscratch, x0
    check_value t0, 23, 20

    # MEPC retains bit 1 only when misa.C permits halfword alignment.
    csrr a4, misa
    andi a4, a4, 4
    srli a4, a4, 1
    ori a4, a4, 0x200
    li t0, 0x203
    .balign 8
    csrrw x0, mepc, t0
    csrrs t1, mepc, x0
    csrrsi t2, mepc, 3
    csrrs a3, mepc, x0
    sw t1, 24(s0)
    sw t2, 28(s0)
    sw a3, 32(s0)
    bne t1, a4, csr_fail
    bne t2, a4, csr_fail
    bne a3, a4, csr_fail

    # M-only standard source enables are limited to bits 3, 7, and 11. Bit 16,
    # Prism's write-back error enable, is outside Spike's model, so leave it clear.
    li t0, 0xfffeffff
    .balign 8
    csrrw x0, mie, t0
    csrrs t1, mie, x0
    csrrci t2, mie, 8
    csrrs a3, mie, x0
    check_value t1, 0x888, 36
    check_value t2, 0x888, 40
    check_value a3, 0x880, 44

    # Each CSR result supplies the next register operand.
    .balign 8
    csrrwi t0, mscratch, 7
    csrrw t1, mscratch, t0
    csrrs t2, mscratch, x0
    check_value t0, 23, 48
    check_value t1, 7, 52
    check_value t2, 23, 56
    finish_csr_test
