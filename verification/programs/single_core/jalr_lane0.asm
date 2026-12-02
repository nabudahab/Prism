# Odd JALR target and link-register result with the jump at an eight-byte boundary.
la x1, target + 1
nop
nop
jalr x5, 0(x1)
li x2, -1
csrwi mie, 0
wfi
.org 0x40
target:
addi x2, x0, 7
nop
csrwi mie, 0
wfi
