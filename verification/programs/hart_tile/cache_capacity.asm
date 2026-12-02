    # Store 1 through 16 at a 16-byte stride, then sum them. Expect x3 = 136.
    # These addresses fit a two-way, eight-set cache with 16-byte lines.
    li x10, PRISM_RAM_BASE + 4096
    li x11, 16
    li x1, 1
fill:
    sw x1, 0(x10)
    addi x10, x10, 16
    addi x1, x1, 1
    addi x11, x11, -1
    bne x11, x0, fill
    li x10, PRISM_RAM_BASE + 4096
    li x11, 16
    li x3, 0
readback:
    lw x2, 0(x10)
    add x3, x3, x2
    addi x10, x10, 16
    addi x11, x11, -1
    bne x11, x0, readback
    csrwi mie, 0
    wfi
