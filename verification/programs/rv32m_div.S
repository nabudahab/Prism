// RV32M division corners, adjacent same-operand pairs (Base divide fusion) and
// the forms that break it, dependencies and control flow, checked against Spike
// at datapath and tile hierarchies; masked WFI completes each run.
.option arch, +m
.global _start
_start:
    la sp, __stack_top - 16
    li s0, PRISM_RAM_BASE + 0x4000
    la s1, corners
    li s2, 10
corner_outer:
    lw a0, 0(s1)
    la s3, corners
    li s4, 10
corner_inner:
    lw a1, 0(s3)
    div a2, a0, a1
    rem a4, a0, a1
    divu a3, a0, a1
    remu a5, a0, a1
    sw a2, 0(s0)
    sw a3, 4(s0)
    sw a4, 8(s0)
    sw a5, 12(s0)
    addi s0, s0, 16
    addi s3, s3, 4
    addi s4, s4, -1
    bnez s4, corner_inner
    addi s1, s1, 4
    addi s2, s2, -1
    bnez s2, corner_outer

    // Reversed orders and repeated selections reuse the same completed pair;
    // remu starts a fresh unsigned pair.
    li a0, -101
    li a1, 7
    rem a2, a0, a1
    div a3, a0, a1
    div a4, a0, a1
    remu a5, a0, a1
    divu a6, a0, a1
    divu a7, a0, a1
    sw a2, 0(s0)
    sw a3, 4(s0)
    sw a4, 8(s0)
    sw a5, 12(s0)
    sw a6, 16(s0)
    sw a7, 20(s0)
    // A divide whose rd is a source of the next divide forces a fresh capture
    // of the produced value: rem a2 after div a0 and rem a3 after div a1.
    // div a1 itself fuses with rem a2.
    div a0, a0, a1
    rem a2, a0, a1
    div a1, a0, a1
    rem a3, a0, a1
    sw a2, 24(s0)
    sw a3, 28(s0)
    // Signedness, swapped sources and an independent instruction break reuse.
    li a0, -101
    li a1, 7
    div a2, a0, a1
    remu a3, a0, a1
    divu a4, a1, a0
    rem a5, a0, a1
    addi t0, zero, 17
    div a6, a0, a1
    sw a2, 32(s0)
    sw a3, 36(s0)
    sw a4, 40(s0)
    sw a5, 44(s0)
    sw a6, 48(s0)
    // Alignment puts the zero-divisor div and its rem in separate 64-bit fetch
    // beats, so the tile fetch model may insert a bubble between them; the
    // retirement stream must match Spike whether or not the pair fuses.
    li a1, 0
    .balign 8
    addi t0, zero, 19
    div a2, a0, a1
    rem a3, a0, a1
    sw a2, 52(s0)
    sw a3, 56(s0)
    addi s0, s0, 60

    // Dependency distances, load-use into a divide, chains and mixing with MUL.
    li a0, 1000003
    li a1, 37
    div a2, a0, a1
    addi a3, a2, 1
    sw a3, 0(s0)
    rem a2, a0, a1
    addi t0, zero, 17
    xor a3, a2, a0
    sw a3, 4(s0)
    sw a1, 8(s0)
    lw t1, 8(s0)
    divu a4, a0, t1
    remu a5, a4, t1
    div a6, a5, a1
    sw a4, 12(s0)
    sw a5, 16(s0)
    sw a6, 20(s0)
    mul a2, a0, a1
    div a3, a2, a1
    mul a4, a3, a3
    rem a5, a4, a0
    sw a5, 24(s0)
    div zero, a0, a1
    divu x0, a0, x0
    rem a2, a0, x0
    div a3, a0, x0
    sw a2, 28(s0)
    sw a3, 32(s0)
    addi s0, s0, 36

    // Deterministic xorshift operands.
    li s5, 96
    li a0, 0x12345678
    li a1, 0x9e3779b9
random_loop:
    slli t0, a0, 13
    xor a0, a0, t0
    srli t0, a0, 17
    xor a0, a0, t0
    slli t0, a0, 5
    xor a0, a0, t0
    slli t0, a1, 7
    xor a1, a1, t0
    srli t0, a1, 9
    xor a1, a1, t0
    srli t2, a1, 20
    div a2, a0, a1
    sw a2, 0(s0)
    divu a3, a0, t2
    sw a3, 4(s0)
    lw a4, 0(s0)
    rem a5, a4, t2
    sw a5, 8(s0)
    remu a6, a0, a1
    sw a6, 12(s0)
    addi s0, s0, 16
    addi s5, s5, -1
    bnez s5, random_loop

    // Dependent branches and JALR on divide results.
    li a0, 7
    li a1, 8
    divu a2, a0, a1
    beq a2, zero, branch_target
    div a3, a0, a0
    sw a3, 0(s0)
branch_target:
    li a1, 1
    la a0, jalr_target
    divu a2, a0, a1
    jalr zero, 0(a2)
    div a3, a0, a0
    sw a3, 4(s0)
jalr_target:
    li a0, 0x600dcafe
    sw a0, 8(s0)
    csrwi mie, 0
    wfi

.section .rodata
.balign 4
corners:
    .word 0x00000000, 0x00000001, 0x80000000, 0xffffffff
    .word 0x7fffffff, 0xdeadbeef, 0x00010001, 0xffff0001
    .word 0x00000007, 0xfffffff9
