.org 0x0

li t0, 1
li t1, 2
nop
nop
nop
nop
bne t0, t1, goHere

ori x12, x0, 0x0001
ori x13, x0, 0x0002
ori x14, x0, 0x0003
ori x15, x0, 0x0004


# A wrong-path word store at RAM offset 0xff would raise a misaligned-store trap on Base.
li t2, PRISM_RAM_BASE + 0xFF
li s0, 0xBABEBEEF
sw s0, 0(t2)

goHere:
    csrwi mie, 0
    wfi

.org 0x200
csrwi mie, 0
wfi
