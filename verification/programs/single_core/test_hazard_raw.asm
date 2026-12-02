.org 0x0

li x1, 2
li x2, 3
li x3, 4
li x4, 5
li x5, 6
li x10, PRISM_RAM_BASE + 0xF8

sub x2, x3, x1
add x6, x2, x4
add x7, x4, x2

sw x6, 0(x10) # RAM offset 0xf8 receives 7.
sw x7, 4(x10) # RAM offset 0xfc also receives 7.

csrwi mie, 0
wfi

.org 0x200
csrwi mie, 0
wfi
