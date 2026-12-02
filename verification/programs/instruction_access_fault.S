#include "prism_memory_map.h"

.option norvc
.option norelax
.section .text.start
.global _start

// The bench writes the jump target to RAM before releasing this program.
// A separate reset clears CPU state after the debug host hands over the bus.
_start:
    la t0, trap_handler
    csrw mtvec, t0
    li t1, PRISM_RAM_BASE
    lw t0, 0(t1)
    jalr x0, 0(t0)

// Four words expose the architectural trap context and handler completion.
trap_handler:
    csrr t0, mepc
    sw t0, 0(t1)
    csrr t0, mcause
    sw t0, 4(t1)
    csrr t0, mtval
    sw t0, 8(t1)
    li t0, 1
    sw t0, 12(t1)
    fence iorw, iorw
    csrwi mie, 0
    wfi
1:
    j 1b
