.org 0x0

li t0, 2
li t1, 1
blt t0, t1, goHere
csrwi mie, 0
wfi

goHere:
    # A taken branch would incorrectly leave 0xbabebeef at RAM offset 0xf0.
    li a3, PRISM_RAM_BASE + 0xF0
    li a4, 0xBABEBEEF
    sw a4, 0(a3)

.org 0x200
csrwi mie, 0
wfi
