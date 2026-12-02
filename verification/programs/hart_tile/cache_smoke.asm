# Write and reload two words in one 16-byte cache line. Expect x2 = 7 and x5 = 9.
    li x10, PRISM_RAM_BASE + 1024
    addi x1, x0, 7
    sw x1, 0(x10)
    lw x2, 0(x10)
    lw x3, 4(x10)
    addi x4, x0, 9
    sw x4, 4(x10)
    lw x5, 4(x10)
    nop
    nop
    csrwi mie, 0
    wfi
