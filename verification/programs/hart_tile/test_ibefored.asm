
.org 0x0000
li x8, PRISM_RAM_BASE + 0x0340
addi x9, x0, 8

loop:
    lw x10, 0(x8)
    addi x10, x10, 3
    addi x8, x8, 8
    addi x9, x9, -1
    bne x9, x0, loop
    csrwi mie, 0
    wfi

.org 0x200
csrwi mie, 0
wfi

.org 0x0340
.word 0x00000000
.word 0x00000000
