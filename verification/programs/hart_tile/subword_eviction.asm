# Byte and halfword writes must preserve neighboring initialized bytes.
    la x10, data_lines
    addi x11, x10, 128
    addi x12, x10, 256
    li x1, 0xdead80fe
    sb x1, 0(x10)
    sh x1, 6(x10)
    sb x1, 11(x10)
    sh x1, 14(x10)
    lb x2, 11(x10)
    lhu x3, 14(x10)
    # In cacheable RAM, a 128-byte stride maps three 16-byte lines to one two-way set.
    sb x1, 3(x11)
    sh x1, 8(x11)
    sh x1, 2(x12)
    sb x1, 13(x12)
    lw x4, 0(x10)
    lw x5, 4(x10)
    lw x6, 8(x10)
    lw x7, 12(x10)
    lw x8, 0(x11)
    lw x9, 8(x11)
    lw x13, 0(x12)
    lw x14, 12(x12)
    # Byte at a line end and byte at the next line start.
    sb x1, 15(x10)
    sb x1, 16(x10)
    lb x15, 15(x10)
    lbu x3, 16(x10)
    # With eight sets, these four offsets touch both halves of two cacheable lines in set 7.
    sh x1, 118(x10)
    sb x1, 127(x10)
    sb x1, 241(x10)
    sh x1, 254(x10)
    csrwi mie, 0
    wfi
    # Align the first line to set 0 of the eight-set, 16-byte-line cache.
    .org 4096 + ((-PRISM_RAM_BASE) & 127)
data_lines:
    .rept 64
    .word 0x44332211
    .endr
