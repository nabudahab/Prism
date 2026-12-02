# The first and third lines share set 0 of an eight-set cache with 16-byte
# lines. The second uses set 4. The final store writes 0x22222223 to the first.
.equ first_line, (PRISM_RAM_BASE + 0x400 + 127) & -128

la x1, line_a
la x2, line_b
la x3, line_c

lw x10, 0(x1)
lw x11, 0(x2)
lw x12, 0(x3)

lw x11, 0(x2)
lw x10, 0(x1)
lw x10, 4(x1)

addi x10, x10, 1
sw x10, 0(x1)

csrwi mie, 0
wfi

.org 0x200
csrwi mie, 0
wfi

.org first_line - PRISM_RAM_BASE
line_a:
.word 0x11111111
.word 0x22222222

.org first_line - PRISM_RAM_BASE + 64
line_b:
.word 0x33333333
.word 0x44444444

.org first_line - PRISM_RAM_BASE + 128
line_c:
.word 0x55555555
.word 0x66666666
