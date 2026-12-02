#include "prism_memory_map.h"
# RAM program for the boot case of testbench/soc/system_tb.sv (TEST_PERIPHERALS=0), entered
# from system_boot.S. Checks the ROM signature, subword preservation and the
# last RAM word, then writes 0x600dcafe (pass) or 0xbad0bad0 (fail) to
# RAM base + 0x1004 and finishes with masked WFI.
.option arch, +zicsr
.section .text.start
.global _start
_start:
    li t0, PRISM_RAM_BASE + 0x1000      # RAM base + 0x1000: system_boot.S's signature
    lw t1, 0(t0)
    li t2, 0xb007c0de
    bne t1, t2, fail
    li t1, 0x11223344
    sw t1, 16(t0)
    li t1, 0xaa
    sb t1, 17(t0)
    li t1, 0xbbcc
    sh t1, 18(t0)
    lw t1, 16(t0)
    li t2, 0xbbccaa44
    bne t1, t2, fail
    li t1, PRISM_RAM_BASE + PRISM_RAM_BYTES - 4      # last installed RAM word
    li t2, 0x89abcdef
    sw t2, 0(t1)
    lw t1, 0(t1)
    bne t2, t1, fail
    li t1, 0x600dcafe
    sw t1, 4(t0)
    csrwi mie, 0
    wfi
fail:
    li t1, 0xbad0bad0
    sw t1, 4(t0)
    csrwi mie, 0
    wfi
