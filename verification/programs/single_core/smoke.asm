# Basic ALU dependency followed by a store/load round trip before masked WFI.
    addi x1, x0, 7
    addi x2, x0, 9
    add x3, x1, x2
    li x10, PRISM_RAM_BASE + 1024
    sw x3, 0(x10)
    lw x4, 0(x10)
    nop
    nop
    csrwi mie, 0
    wfi
