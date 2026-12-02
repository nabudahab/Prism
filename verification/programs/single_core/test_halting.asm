.org 0x0
start:
    li t0, PRISM_RAM_BASE + 0x380
    li   t1, 0xFACEB00C
    li   t2, 1
    bne  t2, t2, SHADOW

    li   a3, 0xABCD1234
    sw   a3, 0(t0)
    csrwi mie, 0
    wfi

SHADOW:
    sw   t1, 4(t0)
    csrwi mie, 0
    wfi

.org 0x200
csrwi mie, 0
wfi
