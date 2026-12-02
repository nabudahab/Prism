# Successful/failed SC, rd==rs1, x0 destination, and reservation replacement.
li x15, PRISM_RAM_BASE + 0x4000
addi x1, x0, 7
sc.w x2, x1, (x15)
lr.w x0, (x15)
sc.w x3, x1, (x15)
sc.w x4, x1, (x15)
addi x10, x15, 0
lr.w x5, (x15)
sc.w x10, x1, (x10)
addi x11, x15, 4
lr.w x6, (x15)
sc.w x7, x1, (x11)
lr.w x8, (x15)
lr.w x9, (x11)
sc.w x12, x1, (x15)
lw x13, 0(x15)
lw x14, 4(x15)
csrwi mie, 0
wfi
.org 0x4000
.word 0x12345678
.word 0xabcdef01
