#include "trap_test.inc"
    test_begin
    li a1, 0x12345678
    li s4, 0
    expect_trap 11, fault_ecall, resume_ecall
fault_ecall:
    ecall
    sw a0, 24(s0) # Younger side effect must be squashed.
resume_ecall:
    check_sentinel
    check_poison
    li t0, 0x12345678
    li t6, 9
    bne a1, t0, trap_fail
    test_end 1
