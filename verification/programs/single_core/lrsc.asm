# Basic reservation and conditional-store sequence for an LR/SC-capable path.
    li x10, PRISM_RAM_BASE + 1024
    addi x1, x0, 7
    sw x1, 0(x10)
    nop
    lr.w x2, (x10)
    nop
    sc.w x3, x1, (x10)
    nop
    csrwi mie, 0
    wfi
