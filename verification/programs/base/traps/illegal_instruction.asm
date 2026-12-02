#include "trap_test.inc"
// With A, GCC defines __riscv_atomic and the core executes AMO, LR and SC, so
// only the encodings that every RV32 core rejects remain; rv32a.S checks A.
#ifdef __riscv_atomic
#define ILLEGAL_TRAPS 3
#else
#define ILLEGAL_TRAPS 6
#endif
    test_begin
    li s4, 0
    expect_trap 2, fault_zero, resume_zero
fault_zero:
    .word 0 # unimp (all-zero illegal encoding)
    sw a0, 24(s0)
resume_zero:
#ifndef __riscv_atomic
    li s4, 0x00c5a52f # Expected mtval with A disabled.
    expect_trap 2, fault_amo, resume_amo
fault_amo:
    .word 0x00c5a52f # amoadd.w a0,a2,(a1)
    sw a0, 24(s0)
resume_amo:
    check_sentinel
    la a1, atomic_data
    li s4, 0x1005a52f # lr.w a0,(a1)
    expect_trap 2, fault_lr, resume_lr
fault_lr:
    .word 0x1005a52f # lr.w a0,(a1)
    sw a0, 24(s0)
resume_lr:
    check_sentinel
    li a2, 0x55667788
    li s4, 0x18c5a52f # sc.w a0,a2,(a1)
    expect_trap 2, fault_sc, resume_sc
fault_sc:
    .word 0x18c5a52f # sc.w a0,a2,(a1)
    sw a0, 24(s0)
resume_sc:
    check_sentinel
    lw t0, 0(a1)
    li t1, 0x11223344
    li t6, 10 # A faulting SC must preserve its target word.
    bne t0, t1, trap_fail
#endif
    li s4, 0x40159513 # Reserved SLLI upper bits, destination a0.
    expect_trap 2, fault_shift, resume_shift
fault_shift:
    .word 0x40159513 # slli a0,a1,1 with reserved upper bits
    sw a0, 24(s0)
resume_shift:
    check_sentinel
    li s4, 0x00003503 # Reserved load size, destination a0.
    expect_trap 2, fault_load_encoding, resume_load_encoding
fault_load_encoding:
    .word 0x00003503 # ld a0,0(x0), reserved on RV32
    sw a0, 24(s0)
resume_load_encoding:
    check_sentinel
    check_poison
    test_end ILLEGAL_TRAPS
.section .data
.balign 4
atomic_data:
    .word 0x11223344
