# Taken branches must squash the younger interrupt-mask and WFI instructions.
addi x1, x0, 1
nop
beq x1, x1, lane1_test
csrwi mie, 0
wfi
addi x2, x0, -1
csrwi mie, 0
wfi
lane1_test:
.balign 8
nop
beq x1, x1, success
csrwi mie, 0
wfi
addi x3, x0, -1
success:
addi x4, x0, 7
csrwi mie, 0
wfi
