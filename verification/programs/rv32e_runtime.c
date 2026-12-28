// ROM restart initializes data/BSS; ECALL and a timer callback exercise the
// selected ABI's trap frame. GPIO publishes success after caller state survives.
#include "prism_memory_map.h"
#include "soc_bench_bindings.h"
#include "riscv.h"
#include "trap.h"

volatile unsigned initialized = 0x12345678;
volatile unsigned callbacks;

void timer_irq_handler(void) {
    BENCH_TIMER_REGS->mtimecmp_high = UINT32_MAX;
    BENCH_TIMER_REGS->mtimecmp_low = UINT32_MAX;
    callbacks++;
}

int main(void) {
    register unsigned saved __asm__("a5") = 0x87654321;
    __asm__ volatile ("ecall" : "+r" (saved) :: "memory");
    if (initialized != 0x12345678 || callbacks != 0 || saved != 0x87654321 ||
        last_fault.mcause != 11) {
        return 1;
    }

    BENCH_TIMER_REGS->mtimecmp_high = 0;
    BENCH_TIMER_REGS->mtimecmp_low = 0;
    csr_write(mie, UINT32_C(1) << IRQ_TIMER);
    csr_set(mstatus, 8u); // MSTATUS.MIE is bit 3.
    while (callbacks == 0) {
        __asm__ volatile ("" : "+r" (saved));
    }
    csr_write(mie, 0);
    csr_clear(mstatus, 8u);
    if (callbacks != 1 || initialized != 0x12345678 || saved != 0x87654321) {
        return 2;
    }

    BENCH_GPIO_A_REGS->output = 0xa5;
    return 0;
}
