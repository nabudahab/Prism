#include "prism_memory_map.h"

    .section .text.start,"ax",@progbits
    .globl _start
    .globl profile_start
    .globl profile_end
_start:
    // Peers execute register operations while hart 0 owns the scratch area.
    csrr t0, mhartid
    beqz t0, primary
    li t1, 256 // Keep peers active during the primary hart's memory accesses.
peer_loop:
    addi t1, t1, -1
    bnez t1, peer_loop
    csrw mie, zero
    wfi
primary:
    la t0, scratch
    li t1, 0x31415926
    li t2, 7
    li a1, PRISM_TIMER_BASE
    la a0, profile_end
    j profile_start

    .balign 16
profile_start:
    // Separate lines keep the store queue busy before the MMIO access.
    sw t1, 0(t0)
    sw t1, 64(t0)
    sw t1, 128(t0)
    sw t1, 192(t0)
    sw t1, 256(t0)
    sw t1, 320(t0)
    sw t1, 384(t0)
    sw t1, 448(t0)
    lw zero, 0(a1)

    // With C, both instructions fit in one 32-bit fetch even without an I-cache.
    addi a5, t0, 512
    .balign 8
#ifdef __riscv_compressed
    .option push
    .option rvc
#endif
    lw a2, 0(a5)
    addi a2, a2, 1
#ifdef __riscv_compressed
    .option pop
#endif

    .balign 8
#ifdef __riscv_mul
    mul a3, t2, t2
    li a4, 49
    bne a3, a4, failed
#endif
#ifdef __riscv_div
    divu a3, a2, t2
    addi a3, a3, 1
    li a4, 147
    bne a3, a4, failed
#else
    li a4, 1024
    bne a2, a4, failed
#endif
    // A cache clean can outlive FENCE. FENCE.I also stops uncached fetch.
    fence rw, rw
    lw a2, 448(t0)
    fence.i
    bne a2, t1, failed
#ifdef __riscv_atomic
    amoadd.w a4, zero, (a5)
    li a3, 1023
    bne a4, a3, failed
#endif
#ifdef __riscv_zcmp
    // A single compressed instruction writes both saved registers.
    .option push
    .option arch, +zcmp
    cm.mvsa01 s0, s1
    .option pop
    bne s0, a0, failed
    bne s1, a1, failed
#endif
    jalr zero, 0(a0)

    .balign 16
profile_end:
    nop
    csrw mie, zero
    wfi
failed:
    j failed

    .section .data
    .balign 64
scratch:
    .space 512 // Eight independent store destinations, 64 bytes apart.
    .word 1023 // The loaded value plus one, divided by seven, yields 146.
