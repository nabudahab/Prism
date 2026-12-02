# All six Zicsr operations: old-value return and resulting CSR contents.
#include "csr_checks.inc"
    li s0, PRISM_RAM_BASE + 0x4000
    li t0, 0xa5a500f0
    csrrw t1, mscratch, t0
    check_value t1, 0, 0
    check_scratch 0xa5a500f0, 4

    li t0, 0xf0f
    csrrs t1, mscratch, t0
    check_value t1, 0xa5a500f0, 8
    check_scratch 0xa5a50fff, 12

    csrrc t1, mscratch, t0
    check_value t1, 0xa5a50fff, 16
    check_scratch 0xa5a500f0, 20

    csrrwi t1, mscratch, 17
    check_value t1, 0xa5a500f0, 24
    check_scratch 17, 28

    csrrsi t1, mscratch, 10
    check_value t1, 17, 32
    check_scratch 27, 36

    csrrci t1, mscratch, 3
    check_value t1, 27, 40
    check_scratch 24, 44
    finish_csr_test
