#include "trap_test.inc"
// With A, SC.W decodes and rv32a.S checks its alignment trap instead.
#ifdef __riscv_atomic
#define STORE_TRAPS 2
#else
#define STORE_TRAPS 3
#endif
    test_begin
    la a1, trap_data
    li a2, 0xaabbccdd
    addi s4, a1, 1
    expect_trap 6, fault_sw, resume_sw
fault_sw:
    sw a2, 1(a1)
    sw a0, 24(s0)
resume_sw:
    addi s4, a1, 3
    expect_trap 6, fault_sh, resume_sh
fault_sh:
    sh a2, 3(a1)
resume_sh:
#ifndef __riscv_atomic
    # Decode faults take priority over the address's alignment.
    addi a3, a1, 2
    li s4, 0x18c6a52f
    expect_trap 2, fault_sc, resume_sc
fault_sc:
    .word 0x18c6a52f # sc.w a0,a2,(a3)
resume_sc:
#endif
    check_sentinel
    check_poison
    lw t0, 0(a1)
    li t1, 0x11223344
    li t6, 10
    bne t0, t1, trap_fail
    lw t0, 4(a1)
    li t1, 0x55667788
    bne t0, t1, trap_fail
    test_end STORE_TRAPS
.section .data
.balign 8
trap_data: .word 0x11223344, 0x55667788
