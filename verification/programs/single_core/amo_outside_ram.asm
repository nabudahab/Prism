# AMOs past installed RAM, at the MMIO base and at the ROM base each raise a
# store/AMO access fault before any access; a misaligned address raises the
# alignment fault instead. The handler reads mcause and mtval, so the reference
# comparison checks both, then resumes after the fault. The final AMO on a RAM
# word shows the faults wrote nothing to rd.
la x7, handler
csrw mtvec, x7
li x14, PRISM_RAM_BASE + 0x400
li x13, PRISM_RAM_BASE + PRISM_RAM_BYTES
li x12, PRISM_MMIO_BASE
li x11, PRISM_BOOT_ROM_BASE
addi x1, x0, 7
addi x2, x0, 3
sw x1, 0(x14)
addi x3, x0, -1
amoadd.w x3, x1, (x13)
amoswap.w x3, x1, (x12)
amoor.w x3, x1, (x11)
addi x10, x13, 2
amoadd.w x3, x1, (x10)
amoadd.w x4, x2, (x14)
lw x9, 0(x14)
csrwi mie, 0
wfi
handler:
csrr x5, mcause
csrr x6, mtval
csrr x7, mepc
addi x7, x7, 4
csrw mepc, x7
mret
