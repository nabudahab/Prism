# From a 128-byte set boundary, offset 0x70 selects the last of eight 16-byte lines.
# After halt and cache cleanup, the word in backing RAM must hold 7.
    .equ set_boundary, (PRISM_RAM_BASE + 0x400 + 127) & -128
    li x10, set_boundary + 0x70
    addi x1, x0, 7
    sw x1, 0(x10)
    nop
    nop
    nop
    csrwi mie, 0
    wfi
