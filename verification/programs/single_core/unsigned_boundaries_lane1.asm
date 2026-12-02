# Unsigned boundary decisions at branches offset four bytes from an eight-byte boundary; compare with Spike.
addi x10, x0, 0

li x1, 0x00000000
li x2, 0xffffffff
.balign 8
nop
bltu x1, x2, case_0_bltu
j failure
case_0_bltu:
addi x10, x10, 1

li x1, 0x00000000
li x2, 0xffffffff
.balign 8
nop
bgeu x1, x2, failure
addi x10, x10, 1

li x1, 0xffffffff
li x2, 0x00000000
.balign 8
nop
bltu x1, x2, failure
addi x10, x10, 1

li x1, 0xffffffff
li x2, 0x00000000
.balign 8
nop
bgeu x1, x2, case_1_bgeu
j failure
case_1_bgeu:
addi x10, x10, 1

li x1, 0x00000000
li x2, 0x00000000
.balign 8
nop
bltu x1, x2, failure
addi x10, x10, 1

li x1, 0x00000000
li x2, 0x00000000
.balign 8
nop
bgeu x1, x2, case_2_bgeu
j failure
case_2_bgeu:
addi x10, x10, 1

li x1, 0xffffffff
li x2, 0xffffffff
.balign 8
nop
bltu x1, x2, failure
addi x10, x10, 1

li x1, 0xffffffff
li x2, 0xffffffff
.balign 8
nop
bgeu x1, x2, case_3_bgeu
j failure
case_3_bgeu:
addi x10, x10, 1

li x1, 0x7fffffff
li x2, 0x80000000
.balign 8
nop
bltu x1, x2, case_4_bltu
j failure
case_4_bltu:
addi x10, x10, 1

li x1, 0x7fffffff
li x2, 0x80000000
.balign 8
nop
bgeu x1, x2, failure
addi x10, x10, 1

li x1, 0x80000000
li x2, 0x7fffffff
.balign 8
nop
bltu x1, x2, failure
addi x10, x10, 1

li x1, 0x80000000
li x2, 0x7fffffff
.balign 8
nop
bgeu x1, x2, case_5_bgeu
j failure
case_5_bgeu:
addi x10, x10, 1

li x1, 0x00000001
li x2, 0xffffffff
.balign 8
nop
bltu x1, x2, case_6_bltu
j failure
case_6_bltu:
addi x10, x10, 1

li x1, 0x00000001
li x2, 0xffffffff
.balign 8
nop
bgeu x1, x2, failure
addi x10, x10, 1

li x1, 0xffffffff
li x2, 0x00000001
.balign 8
nop
bltu x1, x2, failure
addi x10, x10, 1

li x1, 0xffffffff
li x2, 0x00000001
.balign 8
nop
bgeu x1, x2, case_7_bgeu
j failure
case_7_bgeu:
addi x10, x10, 1

csrwi mie, 0
wfi
failure:
li x11, 0xbad
csrwi mie, 0
wfi
