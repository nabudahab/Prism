# A store has no destination register. The adjacent ADD must read the original x4.

  .org 0x0000

  ori x1, x0, 10
  ori x2, x0, 20
  ori x3, x0, 30

  la x6, _start
  # Offset 4 puts 4 into bits [11:7], where an ALU opcode would name rd.
  sw x2, 4(x6)
  add x5, x4, x3

  # This BEQ jumps forward 8 bytes. Its bits [11:7] encode 8 and the taken
  # branch skips the SUB, so RAM offset 8 receives the ADD result.
  beq x0, x0, label
  sub x5, x4, x2

label:
  sw x5, 8(x6)
  csrwi mie, 0
  wfi

.org 0x200
csrwi mie, 0
wfi
