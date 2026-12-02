    # Exercise every aligned byte and halfword offset, sign extension and immediate load consumers.
    li x10, PRISM_RAM_BASE + 4096
    li x1, 0x80ff7f01
    sw x1, 0(x10)
    lb x2, 0(x10)
    add x3, x2, x2
    lb x4, 1(x10)
    addi x5, x4, 1
    lb x6, 2(x10)
    add x7, x6, x6
    lb x8, 3(x10)
    addi x9, x8, 1
    lbu x11, 0(x10)
    lbu x12, 1(x10)
    lbu x13, 2(x10)
    lbu x14, 3(x10)
    lh x15, 0(x10)
    lh x2, 2(x10)
    add x3, x2, x2
    lhu x4, 0(x10)
    lhu x5, 2(x10)
    li x12, 0xdeadbeef
    sb x12, 0(x10)
    sb x12, 1(x10)
    sb x12, 2(x10)
    sb x12, 3(x10)
    lw x6, 0(x10)
    sh x1, 0(x10)
    sh x12, 2(x10)
    lw x7, 0(x10)
    lb x8, 2(x10)
    sb x8, 4(x10)
    lh x9, 2(x10)
    sh x9, 6(x10)
    lw x11, 4(x10)
    # Negative loaded values used immediately in control flow.
    lb x13, 3(x10)
    bge x13, x0, wrong
    addi x14, x0, 1
    lh x3, 2(x10)
    blt x3, x0, done
wrong:
    sw x0, 0(x10)
done:
    # Access the last byte and halfword of installed RAM.
    la x4, __stack_top - 16
    sb x12, 15(x4)
    lbu x5, 15(x4)
    sh x1, 14(x4)
    lh x6, 14(x4)
    lhu x2, 14(x4)
    lb x0, 15(x4)
    csrwi mie, 0
    wfi
