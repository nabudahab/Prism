.org 0x0000

la sp, __stack_top - 4

ADDI t1, x0, 2
ADDI sp, sp, -4
SW t1, 0(sp)

ADDI t1, x0, 4
ADDI sp, sp, -4
SW t1, 0(sp)

JAL ra, mult

halt:
    csrwi mie, 0
    wfi

mult:
    LW t0, 4(sp)
    LW t1, 0(sp)
    ADDI t2, x0, 0
mul_loop:
    BEQ t1, x0, finish
    ANDI a3, t1, 1
    BEQ a3, x0, no_add
    ADD t2, t2, t0
no_add:
    SLLI t0, t0, 1
    SRLI t1, t1, 1
    JAL x0, mul_loop
finish:
    SW t2, 4(sp)
    ADDI sp, sp, 4
    JALR x0, 0(ra)

.org 0x200
csrwi mie, 0
wfi
