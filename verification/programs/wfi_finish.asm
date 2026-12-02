# The speculative WFI must be discarded. The older store and CSR clear must
# complete before the surviving WFI becomes the terminal comparison record.
    jal zero, start
    wfi
start:
    li t0, PRISM_RAM_BASE + 0x1000
    li t1, 0x55
    sw t1, 0(t0)
    li t2, 0x80
    csrw mie, t2
    csrwi mie, 0
    wfi
    sw zero, 0(t0)
