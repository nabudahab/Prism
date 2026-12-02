// Core and tile gate-level workload. Strided loads and partial stores exercise
// the installed caches; the checksum word enters the final dump. The program uses
// x1-x15 only, so RV32E builds run it.
// The test region is the middle half of the first 64 KiB of RAM, or of all of a
// smaller RAM rounded down to 128 bytes, which keeps its bounds 32-byte aligned.
// The program image sits below the region. 2 KiB is the smallest RAM whose region
// holds the strided pass's 0x400 bytes of starting offsets.
#if PRISM_RAM_BYTES < 0x800
#error "gate_level.S needs at least 2 KiB of RAM; select your own program with PROGRAM="
#elif PRISM_RAM_BYTES < 0x10000
#define WORKING_BYTES (PRISM_RAM_BYTES & ~0x7f)
#else
#define WORKING_BYTES 0x10000
#endif
#define REGION_START (PRISM_RAM_BASE + WORKING_BYTES / 4)
#define REGION_END (PRISM_RAM_BASE + WORKING_BYTES / 4 * 3)
#define REGION_BYTES (WORKING_BYTES / 2)
// The strided pass steps 0x1040 bytes, or a quarter of a smaller working size. A
// pointer below REGION_END then stays below the end of RAM after a step, so it never
// wraps past the top of the 32-bit address space.
#if WORKING_BYTES / 4 < 0x1040
#define STRIDE (WORKING_BYTES / 4)
#else
#define STRIDE 0x1040
#endif
.global _start
_start:
    la sp, __stack_top - 16
    csrw mscratch, zero
    // Seed one word per 32 bytes of the region with an xorshift sequence.
    li t0, REGION_START
    li t1, REGION_END
    li t2, 0x12345678
fill:
    slli a0, t2, 13
    xor t2, t2, a0
    srli a0, t2, 17
    xor t2, t2, a0
    slli a0, t2, 5
    xor t2, t2, a0
    sw t2, 0(t0)
    addi t0, t0, 32
    bltu t0, t1, fill

    // Strided read-modify-write, STRIDE apart, with halfword and byte stores.
    // Each pass starts 32 bytes further into the region.
    li s0, 0
    li a5, 0
    li t1, REGION_END
    li t2, STRIDE
outer:
    li s1, REGION_START
    add s1, s1, a5
stride:
    lw a0, 0(s1)
    xor s0, s0, a0
    add s0, s0, s1
    sh s0, 2(s1)
    sb s0, 1(s1)
    add s1, s1, t2
    bltu s1, t1, stride
    addi a5, a5, 32
    li a4, 0x400
    bltu a5, a4, outer

    // Signed and unsigned sub-word loads of the modified words, 516 bytes apart
    // through the region.
    li s1, REGION_START
    li a5, (REGION_BYTES - 4) / 516 + 1
subword:
    lb a0, 1(s1)
    lbu a1, 3(s1)
    lh a2, 2(s1)
    lhu a3, 0(s1)
    add s0, s0, a0
    xor s0, s0, a1
    sub s0, s0, a2
    or a3, a3, s0
    add s0, s0, a3
    call mix
    addi s1, s1, 516
    addi a5, a5, -1
    bnez a5, subword

    csrr a0, mscratch
    add s0, s0, a0
    la t0, checksum
    sw s0, 0(t0)
    csrwi mie, 0
    wfi

// Rotate-and-accumulate through mscratch; exercises jal/jalr and CSR writes.
// Clobbers t0-t2, which the subword loop leaves unused.
mix:
    csrr t0, mscratch
    slli t1, s0, 7
    srli t2, s0, 25
    or t1, t1, t2
    add t0, t0, t1
    sltu t2, t0, t1
    add t0, t0, t2
    csrw mscratch, t0
    ret

    .section .bss
    .balign 4
checksum:
    .space 4
