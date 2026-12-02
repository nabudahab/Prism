# Consecutive CSR accesses and integer/CSR dependencies at aligned instruction positions.
#include "csr_checks.inc"
    li s0, PRISM_RAM_BASE + 0x4000
    .balign 8
    addi t0, x0, 21
    csrrw t1, mscratch, t0   # Adjacent integer producer -> CSR source.
    check_value t1, 0, 0
    check_scratch 21, 4

    .balign 8
    csrrwi x0, mscratch, 3
    csrrsi t1, mscratch, 8   # Consecutive accesses to one CSR preserve ordered old values.
    csrrci t2, mscratch, 1
    csrrs a3, mscratch, x0
    check_value t1, 3, 8
    check_value t2, 11, 12
    check_value a3, 10, 16

    li t0, 0x12345678
    .balign 8
    csrrw t1, mscratch, t0
    addi t2, t1, 1          # CSR old-value result -> integer ALU.
    check_value t1, 10, 20
    check_value t2, 11, 24

    csrrs t1, mscratch, x0
    sw t1, 128(s0)          # CSR result -> store data, then load -> CSR source.
    lw t2, 128(s0)
    csrrw a3, mscratch, t2
    check_value a3, 0x12345678, 28
    check_scratch 0x12345678, 32

    .balign 8
    csrrwi t1, mscratch, 5
    csrrw t2, mscratch, t1  # CSR result -> another CSR's integer operand.
    check_value t1, 0x12345678, 36
    check_value t2, 5, 40
    check_scratch 0x12345678, 44

    # CSR writes to different addresses must each preserve their own result.
    li t0, 0x200
    csrrw x0, mepc, t0
    csrrwi x0, mscratch, 9
    csrrs t1, mepc, x0
    check_value t1, 0x200, 48
    check_scratch 9, 52

    csrrs t1, mscratch, x0
    beq t1, x0, csr_fail    # CSR result -> branch comparison.
    check_value t1, 9, 56
    finish_csr_test
