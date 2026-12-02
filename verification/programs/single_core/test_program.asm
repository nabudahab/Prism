.org 0x0

//Load Word Test
la x4, data_for_lw_test
lw x5, 0(x4)

//Store Word Test
li x6, 0xFEEDBEEF
la x4, __stack_top - 64
sw x6, 0(x4)

csrwi mie, 0
wfi


.org 0x200
csrwi mie, 0
wfi

.org 0xFF0
data_for_lw_test:
.word 0xDEADBEEF
