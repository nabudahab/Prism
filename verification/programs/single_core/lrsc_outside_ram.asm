# LR.W and SC.W past installed RAM, at the MMIO base and at the ROM base each
# raise a load or store access fault before any access; a misaligned address
# raises the alignment fault instead. The handler reads mcause and mtval, so the
# reference comparison checks both, then resumes after the fault. The faults
# leave the reservation on the RAM word, so the final SC.W succeeds.
la x7, handler
csrw mtvec, x7
li x14, PRISM_RAM_BASE + 0x400
li x13, PRISM_RAM_BASE + PRISM_RAM_BYTES
li x12, PRISM_MMIO_BASE
li x11, PRISM_BOOT_ROM_BASE
addi x1, x0, 7
sw x1, 0(x14)
lr.w x2, (x14)
lr.w x3, (x13)
sc.w x4, x1, (x13)
lr.w x3, (x12)
sc.w x4, x1, (x12)
lr.w x3, (x11)
sc.w x4, x1, (x11)
addi x10, x13, 2
lr.w x3, (x10)
sc.w x4, x1, (x10)
sc.w x8, x1, (x14)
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
