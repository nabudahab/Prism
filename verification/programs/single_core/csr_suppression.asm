# x0 destination/source, zero zimm, and unsigned 5-bit immediate handling.
#include "csr_checks.inc"
    li s0, PRISM_RAM_BASE + 0x4000
    li t0, 0xf0
    csrrw x0, mscratch, t0    # rd=x0 still writes the CSR.
    check_scratch 0xf0, 0
    csrrwi x0, mscratch, 31
    check_scratch 31, 4       # zimm=31 is positive, not sign-extended.

    csrrs t1, mscratch, x0
    check_value t1, 31, 8
    csrrc t1, mscratch, x0
    check_value t1, 31, 12
    csrrsi t1, mscratch, 0
    check_value t1, 31, 16
    csrrci t1, mscratch, 0
    check_value t1, 31, 20
    check_scratch 31, 24

    csrrw t1, mscratch, x0   # rs1=x0 writes zero for CSRRW.
    check_value t1, 31, 28
    check_scratch 0, 32
    csrrwi x0, mscratch, 17
    csrrwi t1, mscratch, 0   # zimm=0 writes zero for CSRRWI.
    check_value t1, 17, 36
    check_scratch 0, 40

    li t0, 0xf0
    csrrw x0, mscratch, t0
    li t0, 15
    csrrs x0, mscratch, t0   # rd=x0 does not suppress set/clear operations.
    check_scratch 0xff, 44
    li t0, 0xf0
    csrrc x0, mscratch, t0
    check_scratch 15, 48
    csrrsi x0, mscratch, 16
    check_scratch 31, 52
    csrrci x0, mscratch, 31
    check_scratch 0, 56

    csrrwi x0, mscratch, 7
    # A zero-valued t0 preserves all bits of MSCRATCH on set and clear.
    # Reading back 7 checks the result. A write of the same value is indistinguishable here.
    li t0, 0
    csrrs t1, mscratch, t0
    check_value t1, 7, 60
    csrrc t1, mscratch, t0
    check_value t1, 7, 64
    check_scratch 7, 68
    finish_csr_test
