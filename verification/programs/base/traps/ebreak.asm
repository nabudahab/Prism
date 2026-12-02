#define TEST_BREAKPOINT
#include "trap_test.inc"
    test_begin
    li s4, 0
    expect_trap 3, fault_ebreak, resume_ebreak
fault_ebreak:
    ebreak
    sw a0, 24(s0)
resume_ebreak:
    check_sentinel
    check_poison
    test_end 1
