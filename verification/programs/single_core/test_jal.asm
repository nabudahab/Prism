.org 0x0

jal a5, goHere

//this should not happen
li a3, PRISM_RAM_BASE + 0xF0
li a4, 0xBABEBEEF
sw a4, 0(a3)
sw a5, 4(a3)

goHere:
    csrwi mie, 0
    wfi

.org 0x200
csrwi mie, 0
wfi
