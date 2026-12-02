    # Regression: unsigned ordering across the wrapping-subtraction boundary.
    addi x1, x0, 0
    addi x2, x0, -1
    bltu x1, x2, taken
    nop
    addi x3, x0, 1
    nop
taken:
    csrwi mie, 0
    wfi
