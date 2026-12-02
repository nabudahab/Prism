  .org 0x0000
  li x1, PRISM_RAM_BASE + 0x100 # Base address
  ori x2, x0, 0xAA  # Data pattern
  ori x3, x0, 1
  ori x4, x0, 2

  # The ADD after the store has independent operands and produces 3.
  sw x2, 0(x1)
  add x5, x3, x4

  # Reverse the instruction order. Both stores must leave 0xaa in RAM.
  sub x6, x3, x4
  sw x2, 4(x1)

  csrwi mie, 0
  wfi

.org 0x200
csrwi mie, 0
wfi
