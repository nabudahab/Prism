# The second ADD consumes the first result. Expect x3 = 30 and x4 = 40
# in the retirement trace.
#
# Each pass of the loop places two writes of x5 in MEM and WB while the
# third ADD reads x5 as rs2; expect x6 = 40, the younger result. The first
# pass warms the I-cache so the second issues the three ADDs back to back.

    .org 0x0000

    ori x1, x0, 10
    ori x2, x0, 20

    add x3, x1, x2
    add x4, x3, x1

    ori x7, x0, 2
collision:
    add x5, x1, x1
    add x5, x2, x2
    add x6, x0, x5
    addi x7, x7, -1
    bne x7, x0, collision

    csrwi mie, 0
    wfi

    .org 0x200
    csrwi mie, 0
    wfi
