# Each ADD consumes the preceding result. Expect x2 = 20 and x3 = 40
# in the retirement trace.
.org 0x0000
ori x1, x0, 10
add x2, x1, x1
add x3, x2, x2
csrwi mie, 0
wfi

.org 0x200
csrwi mie, 0
wfi
