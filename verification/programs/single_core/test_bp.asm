.org 0x0

li x3, 5
li x2, 1

loop:
    addi x2, x2, 1
    bne x2, x3, loop
    csrwi mie, 0
    wfi

.org 0x200
csrwi mie, 0
wfi
