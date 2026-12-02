# The adjacent branch consumes the LUI result rather than the unused ALU output.
lui x1, 0x80000
bne x1, x0, success
addi x2, x0, -1
csrwi mie, 0
wfi
success:
addi x2, x0, 7
csrwi mie, 0
wfi
