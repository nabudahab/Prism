// Zmmul retirement and final-RAM workload; masked WFI completes each run.
// Corner cross-product results start at RAM offset 0x4000; pseudo-random loop
// products and dependency/store/load checks follow in the same result buffer.
// Run: make sim configs/base.toml BENCH=datapath_tb CASE=zmmul_lat2
// Assemble the workload even for the negative RV32I run; this directive
// permits encodings in the fixture without enabling them in RTL or Spike.
.option arch, +zmmul
.global _start
_start:
    la sp, __stack_top - 16
    li s0, PRISM_RAM_BASE + 0x4000
    la s1, corners
    li s2, 8
corner_outer:
    lw a0, 0(s1)
    la s3, corners
    li s4, 8
corner_inner:
    lw a1, 0(s3)
    mul a2, a0, a1
    mulh a3, a0, a1
    mulhsu a4, a0, a1
    mulhu a5, a0, a1
    sw a2, 0(s0)
    sw a3, 4(s0)
    sw a4, 8(s0)
    sw a5, 12(s0)
    // MULHSU has different signedness for each source: test the reverse.
    mulhsu a6, a1, a0
    sw a6, 16(s0)
    addi s0, s0, 20
    addi s3, s3, 4
    addi s4, s4, -1
    bnez s4, corner_inner
    addi s1, s1, 4
    addi s2, s2, -1
    bnez s2, corner_outer

    // Dependency distances one, two and three, then a multiply chain.
    li a0, 0x80000001
    li a1, 0xffffffff
    mul a2, a0, a1
    addi a3, a2, 1
    sw a3, 0(s0)
    mulh a2, a0, a1
    addi t0, zero, 17
    xor a3, a2, a0
    sw a3, 4(s0)
    mulhsu a2, a0, a1
    addi t0, zero, 18
    addi t1, zero, 19
    add a3, a2, a1
    sw a3, 8(s0)
    mulhu a2, a0, a1
    mulh a3, a2, a0
    mulhsu a4, a3, a1
    sw a4, 12(s0)
    mul zero, a0, a1
    addi t0, zero, 23
    sw t0, 16(s0)
    addi s0, s0, 20

    // Repeat deterministic xorshift operands in a loop. Immediate stores,
    // load-use consumers and multiply chains are compared with Spike.
    li s5, 64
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
    mul a2, a0, a1
    sw a2, 0(s0)
    lw a3, 0(s0)
    mulh a4, a3, a1
    sw a4, 4(s0)
    mulhsu a5, a0, a1
    sw a5, 8(s0)
    mulhu a6, a0, a1
    sw a6, 12(s0)
    mul a7, a5, a6
    sw a7, 16(s0)
    addi s0, s0, 20
    addi s5, s5, -1
    bnez s5, random_loop

    // A dependent taken branch cancels the sequential multiply/store.
    li a0, 7
    li a1, 0
    mul a2, a0, a1
    beq a2, zero, branch_target
    mul a3, a0, a0
    sw a3, 0(s0)
branch_target:
    li a1, 1
    la a0, jalr_target
    mul a2, a0, a1
    jalr zero, 0(a2)
    mul a3, a0, a0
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
