    .org 0x0000
    ori x1, x0, 10
    ori x2, x0, 20

    # The subtraction consumes the preceding addition's result; exact issue
    # placement depends on the configured scheduler and hazard handling.
    add x3, x1, x2
    sub x4, x3, x1

    # The branch must observe the subtraction result, not the old nonzero x5.
    ori x5, x0, 1 # Init x5 to non-zero
    sub x5, x1, x1
    beq x5, x0, label

    # Should be skipped
    li x6, 0xDEAD
    csrwi mie, 0
    wfi

label:
    li x6, 0xBEEF
    csrwi mie, 0
    wfi

.org 0x200
csrwi mie, 0
wfi
