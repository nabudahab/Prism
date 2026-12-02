// RAM-linked access-fault workload using benchmarks/start.S. Use uncached data
// so each store fault has a precise instruction boundary. Older stores must
// remain visible after a store and a load to PRISM_RAM_BASE + 0x20000 fault;
// that address must lie past installed RAM within its reserved window.
// The handler adds mcause, mepc and mtval to the checksum and resumes after
// the faulting instruction. A zero mtval (as supplied by Hazard3) contributes
// the requested address instead; nonzero mtval values participate directly.
// The checksum includes the post-trap instructions and older stored values.
// Run: make sim verification/configs/singlecycle.toml CASE=store_queue_fault
#include <stdint.h>
#include "prism_memory_map.h"

static uint32_t buffer[0x1000 / 4] __attribute__((aligned(0x1000)));
volatile uint32_t store_queue_fault_checksum;

// a0 = buffer base, a1 = uninstalled address; returns the checksum in a0.
uint32_t store_queue_fault_workload(uint32_t *base, uint32_t gap);
__asm__(
    ".text\n"
    ".global store_queue_fault_workload\n"
    "store_queue_fault_workload:\n"
    "    addi sp, sp, -16\n"
    "    sw s0, 12(sp)\n"
    "    sw s1, 8(sp)\n"
    "    csrr s1, mtvec\n"
    "    la t0, store_queue_fault_handler\n"
    "    csrw mtvec, t0\n"
    "    li s0, 0\n"
    "    # Seed four spaced words before the faulting store.\n"
    "    li t1, 0x11111111\n"
    "    sw t1, 0(a0)\n"
    "    sw t1, 0x80(a0)\n"
    "    sw t1, 0x100(a0)\n"
    "    sw t1, 0x180(a0)\n"
    "    # Store to uninstalled RAM: precise store access fault.\n"
    "    li t2, 0x22222222\n"
    "    sw t2, 0(a1)\n"
    "    addi s0, s0, 1\n"
    "    # A younger store after the trap, then a load it covers.\n"
    "    sw t2, 4(a0)\n"
    "    lw t3, 4(a0)\n"
    "    add s0, s0, t3\n"
    "    # Load from uninstalled RAM: precise load access fault.\n"
    "    lw t3, 0(a1)\n"
    "    addi s0, s0, 3\n"
    "    # Older stores reached memory.\n"
    "    lw t3, 0(a0)\n"
    "    add s0, s0, t3\n"
    "    lw t3, 0x80(a0)\n"
    "    add s0, s0, t3\n"
    "    lw t3, 0x100(a0)\n"
    "    add s0, s0, t3\n"
    "    lw t3, 0x180(a0)\n"
    "    add s0, s0, t3\n"
    "    csrw mtvec, s1\n"
    "    mv a0, s0\n"
    "    lw s0, 12(sp)\n"
    "    lw s1, 8(sp)\n"
    "    addi sp, sp, 16\n"
    "    ret\n"
    "\n"
    "    # Record the trap and resume after the faulting instruction.\n"
    "    .balign 4\n"
    "store_queue_fault_handler:\n"
    "    csrr t4, mcause\n"
    "    add s0, s0, t4\n"
    "    csrr t4, mepc\n"
    "    add s0, s0, t4\n"
    "    csrr t5, mtval\n"
    "    bnez t5, 1f\n"
    "    mv t5, a1\n"
    "1:\n"
    "    add s0, s0, t5\n"
    "    addi t4, t4, 4\n"
    "    csrw mepc, t4\n"
    "    mret\n"
);

void benchmark_main(void) {
    store_queue_fault_checksum = store_queue_fault_workload(buffer, PRISM_RAM_BASE + 0x20000u);
}
