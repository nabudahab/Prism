# Repeated calls exercise predicted JAL and immediate consumers of its link value.
addi x4, x0, 4
nop
loop:
jal x1, body
nop
addi x4, x4, -1
bne x4, x0, loop
csrwi mie, 0
wfi
.balign 8
body:
addi x2, x1, 3
add x3, x0, x1
jalr x0, 0(x1)
nop
