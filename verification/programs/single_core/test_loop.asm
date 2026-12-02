
.org 0x0000

addi x5, x0, 2

loop:
    addi x5,x5, -1
    bne x5, x0, loop

    csrwi mie, 0
    wfi


.org 0x200
csrwi mie, 0
wfi
