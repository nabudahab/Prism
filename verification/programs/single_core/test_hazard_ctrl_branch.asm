.org 0x0

li x4, PRISM_RAM_BASE + 0xF8
li x5, 0xA
li x6, 0xA
beq x5, x6, target
li x5, 0xABCDEFAB

target:
sw x5, 0(x4)
csrwi mie, 0
wfi

# The store writes 10 to RAM offset 0xf8.

.org 0x200
csrwi mie, 0
wfi
