    # Regression: JALR must clear bit zero of its computed target.
    la x1, target + 1
    nop
    nop
    jalr x0, 0(x1)
    nop
target:
    addi x2, x0, 7
    nop
    csrwi mie, 0
    wfi
