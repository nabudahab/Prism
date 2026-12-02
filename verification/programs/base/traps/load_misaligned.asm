#include "trap_test.inc"
// With A, LR.W decodes and rv32a.S checks its alignment trap instead.
#ifdef __riscv_atomic
#define LOAD_TRAPS 3
#else
#define LOAD_TRAPS 4
#endif
    test_begin
    la a1, trap_data
    addi s4, a1, 1
    expect_trap 4, fault_lw, resume_lw
fault_lw:
    lw a0, 1(a1)
    sw a0, 24(s0)
resume_lw:
    check_sentinel
    addi s4, a1, 1
    expect_trap 4, fault_lh, resume_lh
fault_lh:
    lh a0, 1(a1)
resume_lh:
    check_sentinel
    addi s4, a1, 3
    expect_trap 4, fault_lhu, resume_lhu
fault_lhu:
    lhu a0, 3(a1)
resume_lhu:
    check_sentinel
#ifndef __riscv_atomic
    addi a2, a1, 2
    # Decode faults take priority over the address's alignment.
    li s4, 0x1006252f
    expect_trap 2, fault_lr, resume_lr
fault_lr:
    .word 0x1006252f # lr.w a0,(a2)
resume_lr:
    check_sentinel
#endif
    check_poison
    test_end LOAD_TRAPS
.section .data
.balign 8
trap_data: .word 0x11223344, 0x55667788
