# With four-byte instructions, odd_start is at RAM offset 0x10 on an eight-byte boundary.
# The branch loop at offset 0x24 and the JALR target at offset 0x54 start in the upper word.
auipc x10, 0
jal x1, odd_start
csrwi mie, 0
wfi
odd_start:
addi x5, x0, 1
addi x6, x5, 2
beq x6, x6, odd_loop
csrwi mie, 0
wfi
odd_loop:
addi x8, x8, 1
addi x9, x0, 5
blt x8, x9, odd_loop
addi x11, x0, 123
sw x11, 1024(x10)
la x12, odd_finish
jalr x13, x12, 0
csrwi mie, 0
wfi
csrwi mie, 0
wfi
odd_finish:
addi x14, x13, 0
csrwi mie, 0
wfi
