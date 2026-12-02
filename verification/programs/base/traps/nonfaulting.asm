#include "trap_test.inc"
    test_begin
    # Reserved bad target is harmless when the branch isn't taken.
    .word 0x00001163 # Exact not-taken BNE x0,x0,+2
    la a1, trap_data
    lb t0, 1(a1)
    lbu t0, 3(a1)
    sb x0, 1(a1)
    lh t0, 2(a1)
    lhu t0, 0(a1)
    sh x0, 2(a1)
    lw t0, 4(a1)
    sw t0, 4(a1)
    # JALR's low-bit masking must not create a misalignment trap for target+1.
    la t0, aligned_target+1
    jalr x0, 0(t0)
    sw a0, 24(s0)
aligned_target:
    check_poison
    test_end 0
.balign 4
bad_target: csrwi mie, 0
    wfi
.section .data
.balign 8
trap_data: .word 0x11223344, 0x55667788
