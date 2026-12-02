.org 0x0

li a3, PRISM_RAM_BASE + 0xF0

jalr x0, 0(a3)

//this should not happen

li a4, 0xBABEBEEF
sw a4, 0(a3)


.org 0xF0
csrwi mie, 0
wfi

.org 0x200
csrwi mie, 0
wfi
