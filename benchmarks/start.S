# The runners zero-fill BSS and start every hart at the RAM base. Hart 0
# calls benchmark_main; other harts call benchmark_hart with their hart ID.
# A multi-hart image reserves private stacks in the unchecked RAM range.
# Returning from either entry point clears mie before terminal WFI under
# +FINISH_ON_WFI (docs/verification.md).
#include "prism_memory_map.h"

.section .text.start
.global _start
_start:
    csrwi mie, 0
#if PRISM_HART_COUNT > 1
    csrr a0, mhartid
    # Each 4 KiB stack grows down from the end of its slot.
    .equ HART_STACK_SHIFT, 12
    la sp, .Lhart_stacks
    addi t0, a0, 1
    slli t0, t0, HART_STACK_SHIFT
    add sp, sp, t0
    bnez a0, .Lsecondary
    call benchmark_main
    j .Lfinish
.Lsecondary:
    call benchmark_hart
.Lfinish:
#else
    csrr t0, mhartid
    bnez t0, benchmark_park
    la sp, __stack_top
    call benchmark_main
#endif
    csrwi mie, 0
benchmark_park:
    wfi
    j benchmark_park

#if PRISM_HART_COUNT > 1
.weak benchmark_hart
.type benchmark_hart, @function
benchmark_hart:
    ret
.size benchmark_hart, . - benchmark_hart

.section .unchecked.stacks,"aw",@nobits
.balign 16
.Lhart_stacks:
    .space PRISM_HART_COUNT * (1 << HART_STACK_SHIFT)
#endif
