#include "prism_memory_map.h"

    .section .text.start,"ax",@progbits
    .globl _start
    .globl profile_start
    .globl profile_end
_start:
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

    // Keep the dependent pairs in the same 8-byte fetch beats.
    .balign 8
    lw a2, 512(t0)
    addi a2, a2, 1

    .balign 8
    divu a3, a2, t2
    addi a3, a3, 1
    li a4, 147
    bne a3, a4, failed
    // A cache clean can outlive FENCE. FENCE.I also stops uncached fetch.
    fence rw, rw
    lw a2, 448(t0)
    fence.i
    bne a2, t1, failed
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
