# One hart reserves the word at RAM offset 0x80 and attempts to store 1 there. Both
# core and tile regression require the core to declare native Zalrsc.

        .org 0x0000          # Core 0 start
        li    x4, 0x2FC0     # x4 is unused by the reservation sequence.
        li x10, PRISM_RAM_BASE + 0x80
        addi  x3, x0, 0x01
        lr.w  x11, (x10)
        sc.w  x2, x3, (x10)
        csrwi mie, 0
        wfi

        .org 0x80
        .word 0x11111111

        .org 0x0200
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        csrwi mie, 0
        wfi
