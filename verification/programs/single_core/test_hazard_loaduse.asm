
.org 0x0
li x2, PRISM_RAM_BASE + 0xF8
lw x3, 0(x2)
sw x3, 8(x2)
csrwi mie, 0
wfi

.org 0xF8
.word 0xFEEEEEED
// RAM word at offset 0x100 receives 0xFEEEEEED from the load at offset 0xf8.

.org 0x200
csrwi mie, 0
wfi
