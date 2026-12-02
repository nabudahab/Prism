.org 0x0

li t0, 1
li t1, 2
nop
nop
nop
nop
blt t0, t1, goHere

# A wrong-path word store at RAM offset 0xff would raise a misaligned-store trap on Base.
li a3, PRISM_RAM_BASE + 0xFF
li a4, 0xBABEBEEF
sw a4, 0(a3)
nop
nop
nop
nop

goHere:
    csrwi mie, 0
    wfi

.org 0x200
csrwi mie, 0
wfi
