
.org 0x0000

li x4, PRISM_RAM_BASE + 0x0300
addi x5, x0, 5

loop:
    lw x6, 0(x4)
    addi x6, x6, 1
    sw x6, 0(x4)
    addi x5,x5, -1
    bne x5, x0, loop
    csrwi mie, 0
    wfi


.org 0x200
csrwi mie, 0
wfi

.org 0x0300
.word 0x0000002A
.word 0x00000000
