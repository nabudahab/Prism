# Nonzero positive and negative JALR immediates, including odd target masking.
la x1, target - 3
nop
nop
nop
jalr x5, 4(x1)
addi x2, x0, -1
csrwi mie, 0
wfi
.org 0x40
target:
addi x2, x0, 7
la x1, final_target + 5
.balign 8
nop
jalr x6, -4(x1)
csrwi mie, 0
wfi
.org 0x80
final_target:
addi x3, x0, 9
nop
csrwi mie, 0
wfi
