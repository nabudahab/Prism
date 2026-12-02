# Set s0 to the signature base. check_value clobbers a5, so pass the observed
# value in another register. check_scratch also clobbers a4. finish_csr_test
# writes the success flag through a0 and halts.
.option arch, +zicsr
.macro check_value reg, expected, offset
    li a5, \expected
    sw \reg, \offset(s0)
    bne \reg, a5, csr_fail
.endm
.macro check_scratch expected, offset
    csrrs a4, mscratch, x0
    check_value a4, \expected, \offset
.endm
.macro finish_csr_test
    li a0, 1
    sw a0, 252(s0)             # Success signature: the word at RAM offset 0x40fc holds 1.
    csrwi mie, 0
    wfi
csr_fail:
    sw x0, 252(s0)
    csrwi mie, 0
    wfi
.endm
