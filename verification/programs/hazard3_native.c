#include <stdint.h>
#include "prism_memory_map.h"
#include "soc_bench_bindings.h"
#include "riscv.h"

// ROM-loaded Hazard3 application: the MISA bits for I, M, A and C, A
// read/modify/write and local reservations in RAM, a load from another line
// directly behind an LR.W and an SC.W, and the atomics' access faults beyond
// installed RAM, at the UART and at the boot ROM.
// The compiler's package-derived -march also emits compressed instructions.
// Prints NATIVE PASS only after every result matches.
static volatile uint32_t cell = 41;
static volatile uint32_t reservation_cell;
static volatile uint32_t lines[8] __attribute__((aligned(16))) = {0x11112222, 0, 0, 0, 0x33334444};

// a0 = address outside installed RAM, a1 = a RAM word. Returns the mcause of
// an AMOADD.W, an LR.W and, after an LR.W of the RAM word, an SC.W at a0, one
// per nibble with the AMO's highest, then the rd of a second SC.W at a0:
// 0x7571 for store, load and store access faults and an SC that fails
// without a reservation, which Hazard3 completes without a bus access. The
// handler resumes after each faulting instruction, all of which are 4 bytes,
// then mtvec is restored.
uint32_t outside_ram_causes(uintptr_t address, volatile uint32_t *ram);
__asm__(
    ".pushsection .text\n"
    ".global outside_ram_causes\n"
    "outside_ram_causes:\n"
    "    csrr t0, mtvec\n"
    "    la t1, outside_ram_handler\n"
    "    csrw mtvec, t1\n"
    "    li t2, 0\n"
    "    li t3, 1\n"
    "    amoadd.w t4, t3, (a0)\n"
    "    lr.w t4, (a0)\n"
    "    lr.w t4, (a1)\n"
    "    sc.w t4, t3, (a0)\n"
    "    sc.w t4, t3, (a0)\n"
    "    slli t2, t2, 4\n"
    "    or t2, t2, t4\n"
    "    csrw mtvec, t0\n"
    "    mv a0, t2\n"
    "    ret\n"
    "\n"
    "    .balign 4\n"
    "outside_ram_handler:\n"
    "    slli t2, t2, 4\n"
    "    csrr t5, mcause\n"
    "    or t2, t2, t5\n"
    "    csrr t5, mepc\n"
    "    addi t5, t5, 4\n"
    "    csrw mepc, t5\n"
    "    mret\n"
    ".popsection\n"
);

int main(void) {
    uint32_t previous;
    uint32_t reserved;
    uint32_t success;
    uint32_t failure;
    uint32_t addend = 7;
    uint32_t replacement = 99;
    __asm__ volatile ("amoadd.w %0, %2, (%1)" : "=r"(previous) : "r"(&cell), "r"(addend) : "memory");
    __asm__ volatile (
        "lr.w %0, (%3)\n"
        "sc.w %1, %4, (%3)\n"
        "sc.w %2, %4, (%3)\n"
        : "=&r"(reserved), "=&r"(success), "=&r"(failure)
        : "r"(&cell), "r"(replacement) : "memory");
    // The delay outlasts the lock that the LR.W holds, so the SC.W waits for a new one.
    uint32_t linked;
    uint32_t behind_lr;
    uint32_t stored;
    uint32_t behind_sc;
    __asm__ volatile (
        "lr.w %0, (%4)\n"
        "lw %1, 16(%4)\n"
        ".rept 64\n"
        "nop\n"
        ".endr\n"
        "sc.w %2, %5, (%4)\n"
        "lw %3, 16(%4)\n"
        : "=&r"(linked), "=&r"(behind_lr), "=&r"(stored), "=&r"(behind_sc)
        : "r"(lines), "r"(replacement) : "memory");
    unsigned pipelined = linked == 0x11112222 && behind_lr == 0x33334444 && stored == 0 &&
        behind_sc == 0x33334444 && lines[0] == replacement;
    // MISA bits I, M, A and C must agree with the exported compiler ISA.
    unsigned ok = (csr_read(misa) & 0x1105) == 0x1105 && previous == 41 &&
        reserved == 48 && success == 0 && failure != 0 && cell == 99 &&
        pipelined &&
        outside_ram_causes(PRISM_RAM_BASE + PRISM_RAM_BYTES, &reservation_cell) == 0x7571 &&
        outside_ram_causes(BENCH_UART_ADDRESS, &reservation_cell) == 0x7571 &&
        outside_ram_causes(PRISM_BOOT_ROM_BASE, &reservation_cell) == 0x7571;
    const char *message = ok ? "NATIVE PASS\n" : "NATIVE FAIL\n";
    for (const char *cursor = message; *cursor; ++cursor) {
        while (!(BENCH_UART_REGS->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        }
        BENCH_UART_REGS->tx = *cursor;
    }
    for (;;) {
    }
}
