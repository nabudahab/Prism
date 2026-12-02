#include "prism_memory_map.h"
#include "trap_test.inc"

# Start just past MMIO. If RAM or ROM follows it, skip to the first
# instruction-aligned address beyond that window, wrapping at the RV32 limit.
.set unmapped_fault_pc, (PRISM_MMIO_LAST + 1) & 0xffffffff
.rept 2
    .if (unmapped_fault_pc >= PRISM_BOOT_ROM_BASE) && (unmapped_fault_pc <= PRISM_BOOT_ROM_LAST)
        .set unmapped_fault_pc, (PRISM_BOOT_ROM_LAST + 4) & 0xfffffffc
    .elseif (unmapped_fault_pc >= PRISM_RAM_BASE) && (unmapped_fault_pc <= PRISM_RAM_LAST)
        .set unmapped_fault_pc, (PRISM_RAM_LAST + 4) & 0xfffffffc
    .endif
.endr
.if (unmapped_fault_pc >= PRISM_MMIO_BASE) && (unmapped_fault_pc <= PRISM_MMIO_LAST)
    .error "instruction_access_fault needs an unmapped instruction address"
.endif

    test_begin
    li a1, PRISM_UART_BASE
    mv s4, a1
    expect_trap 1, PRISM_UART_BASE, resume_mmio
    jalr x0, 0(a1)
resume_mmio:
    # On an aligned jump the fetch faults at the target PC.
    li a1, unmapped_fault_pc
    mv s4, a1
    expect_trap 1, unmapped_fault_pc, resume_unmapped
    jalr x0, 0(a1)
resume_unmapped:
    check_sentinel
    test_end 2
