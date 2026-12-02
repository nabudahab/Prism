#include "prism_memory_map.h"
# ROM fixture for the boot case of testbench/soc/system_tb.sv: publishes a signature made
# from its first instruction and a ROM word, then jumps to the separately linked RAM image
# (system_ram.S or system_mmio.S).
# The SoC bench case table builds it for the boot and FPGA cases.
.section .text.start
.global _start
_start:
    # Skipping this 4-byte instruction makes the signature wrong. It changes only the
    # stored value: a wrong address could trap, and mtvec may restart at _start.
    lui a0, 0x5a5a5
    la t0, rom_magic
    lw t1, 0(t0)           # exercise data reads from ROM as well as fetch
    xor t1, t1, a0         # 0xb007c0de
    li t2, PRISM_RAM_BASE + 0x1000      # RAM base + 0x1000, the bench's word index 0x400
    sw t1, 0(t2)           # boot signature in RAM
    li t0, PRISM_RAM_BASE      # RAM entry
    jalr zero, 0(t0)       # enter the separately linked RAM image
.balign 16
rom_magic:
    .word 0xb007c0de ^ 0x5a5a5000
