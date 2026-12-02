# Issue 16 consecutive word stores. Expect ones at RAM offsets 0x1000 through 0x103c
# in the final RAM comparison. The runner times the whole program.

.org 0x0000
    li x1, PRISM_RAM_BASE + 0x1000
    li x2, 1        # Data value

    sw x2, 0(x1)
    sw x2, 4(x1)
    sw x2, 8(x1)
    sw x2, 12(x1)
    sw x2, 16(x1)
    sw x2, 20(x1)
    sw x2, 24(x1)
    sw x2, 28(x1)
    sw x2, 32(x1)
    sw x2, 36(x1)
    sw x2, 40(x1)
    sw x2, 44(x1)
    sw x2, 48(x1)
    sw x2, 52(x1)
    sw x2, 56(x1)
    sw x2, 60(x1)

    csrwi mie, 0
    wfi

.org 0x200
csrwi mie, 0
wfi
