  .org 0x0000
  li x1, PRISM_RAM_BASE + 0x100
  sw x0, 0(x1) # clear

loop:
  lw x2, 0(x1) # load 0
  bne x2, x0, loop # dependent branch. Should NOT be taken. If taken (address forwarded), it loops.
  li x3, 0xF00D

  sw x3, 0(x1) # store 0xF00D
  csrwi mie, 0
  wfi

.org 0x200
  csrwi mie, 0
  wfi
