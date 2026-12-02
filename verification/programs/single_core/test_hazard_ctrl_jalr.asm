.org 0x0

li x4, PRISM_RAM_BASE + 0xFF8
li x5, PRISM_RAM_BASE + 0xFC
jalr x1, 0(x5)
li x5, 0xFEEDBEEF

.org 0xFC
sw x5, 0(x4)
csrwi mie, 0
wfi

# RAM offset 0xff8 receives the JALR target address.
.org 0x200
csrwi mie, 0
wfi
