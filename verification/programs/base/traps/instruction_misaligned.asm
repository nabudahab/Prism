#include "trap_test.inc"
    test_begin
    # A bad target on a not-taken branch must not trap.
    .word 0x00001163 # Exact BNE x0,x0,+2; prevent assembler long-branch expansion.
    la s4, fault_beq+2
    expect_trap 0, fault_beq, resume_beq
fault_beq:
    .word 0x00000163 # Exact BEQ x0,x0,+2
    sw a0, 24(s0)
resume_beq:
    la s4, fault_jal+2
    expect_trap 0, fault_jal, resume_jal
fault_jal:
    .word 0x0020056f # Exact JAL a0,+2
    sw a0, 24(s0)
resume_jal:
    check_sentinel
    la a1, bad_target+3
    la s4, bad_target+2 # JALR clears bit 0 first.
    expect_trap 0, fault_jalr, resume_jalr
fault_jalr:
    jalr a0, 0(a1)
    sw a0, 24(s0)
resume_jalr:
    check_sentinel
    check_poison
    test_end 3
.balign 4
bad_target:
    csrwi mie, 0
    wfi
