# A write to x0 must leave the adjacent branch comparison reading zero.
addi x2, x0, 1
nop
addi x0, x0, 1
beq x0, x2, failure
addi x3, x0, 7
csrwi mie, 0
wfi
failure:
addi x3, x0, -1
csrwi mie, 0
wfi
