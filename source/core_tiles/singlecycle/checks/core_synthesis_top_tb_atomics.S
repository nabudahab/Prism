// RAM image of verification/programs/rv32a.S for core_synthesis_top_tb's
// atomics case, entered at RAM_BASE.
#include "prism_memory_map.h"
.section .text.start
.global _start
_start:
#include "../../../../verification/programs/rv32a.S"
