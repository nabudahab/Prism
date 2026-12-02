# The ADDI consumes the load immediately. Expect x3 = 0x7338.
  .org 0x0000

  li x4, PRISM_RAM_BASE + 0x0F0
  lw    x11, 0(x4)
  addi x3, x11, 0x1

  csrwi mie, 0
  wfi

  .org 0x00F0
  .word 0x7337


.org 0x200
csrwi mie, 0
wfi
