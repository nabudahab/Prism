# A 128-byte stride places three lines in one set of the eight-set, two-way
# D-cache. Reload all three to check that eviction preserves each store.
    li x10, PRISM_RAM_BASE + 1024
    addi x1, x0, 11
    sw x1, 0(x10)
    addi x2, x0, 22
    sw x2, 128(x10)
    addi x3, x0, 33
    sw x3, 256(x10)
    lw x4, 0(x10)
    lw x5, 128(x10)
    lw x6, 256(x10)
    nop
    nop
    csrwi mie, 0
    wfi
