// Flat-memory E-mode program. The handler checks cause/mtval and resumes after
// each upper-register instruction; the result block starts at RAM offset 0x1000.
    la t0, handler
    csrw mtvec, t0
    li s0, 0
    li ra, 7
    li sp, 11
    li a5, 13

    .word 0x00100813 // addi x16,x0,1
    .word 0x00100f93 // addi x31,x0,1
    .word 0x00180193 // addi x3,x16,1
    .word 0x01f081b3 // add x3,x1,x31
    .word 0x00082183 // lw x3,0(x16)
    .word 0x00002f83 // lw x31,0(x0)
    .word 0x01002023 // sw x16,0(x0)
    .word 0x001fa023 // sw x1,0(x31)
    .word 0x00080063 // beq x16,x0,0
    .word 0x0000086f // jal x16,0
    .word 0x000f8067 // jalr x0,0(x31)
    .word 0x340811f3 // csrrw x3,mscratch,x16
    .word 0x34009ff3 // csrrw x31,mscratch,x1
    .word 0x03f081b3 // mul x3,x1,x31

    li t0, 14
    bne s0, t0, fail
    li t0, 7
    bne ra, t0, fail
    li t0, 11
    bne sp, t0, fail
    li t0, 13
    bne a5, t0, fail
#ifdef __riscv_mul
    mul a4, ra, sp
    li t0, 77
    bne a4, t0, fail
    div a4, a4, ra
    bne a4, sp, fail
#endif
    li t0, PRISM_RAM_BASE + 0x1000
    sw s0, 0(t0)
    csrr a4, misa
    sw a4, 4(t0)
    li a0, -1
    srli a0, a0, 31
    sw a0, 8(t0)
    csrwi mscratch, 31
    csrr a1, mscratch
    sw a1, 12(t0)
    j finish

handler:
    csrr t0, mcause
    li t1, 2
    bne t0, t1, fail
    csrr t0, mepc
    lw t1, 0(t0)
    csrr t2, mtval
    bne t1, t2, fail
    addi t0, t0, 4
    csrw mepc, t0
    addi s0, s0, 1
    mret

fail:
    li t0, PRISM_RAM_BASE + 0x1000
    li t1, -1
    sw t1, 0(t0)
finish:
    csrwi mie, 0
    wfi
