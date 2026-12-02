li x1, 10
li x2, 20
nop
nop
nop
nop
nop
nop
nop
nop
nop
nop
nop
nop
nop
nop
add x3, x2, x1
csrwi mie, 0
wfi

.org 0x200
csrwi mie, 0
wfi
