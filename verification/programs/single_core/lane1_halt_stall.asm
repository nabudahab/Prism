# An interrupt-mask and WFI sequence follows a store waiting for memory.
li x10, PRISM_RAM_BASE + 1024
addi x1, x0, 7
sw x1, 0(x10)
csrwi mie, 0
wfi
