#include <stdint.h>
#include "prism_memory_map.h"
#include "soc_bench_bindings.h"

// ROM-loaded RAM application for every supplied core/cache combination. Rewrites
// a function after executing it, then checks that FENCE/FENCE.I publish each
// replacement. VISIBILITY PASS requires all four calls to return the new value.
static volatile uint32_t code[4] __attribute__((aligned(16)));

int main(void) {
    unsigned ok = 1;
    for (unsigned value = 1; value <= 4; ++value) {
        code[0] = (value << 20) | 0x00000513; // addi a0,x0,value
        code[1] = 0x00008067; // jalr x0,0(ra)
        __asm__ volatile ("fence rw,rw\n\tfence.i" ::: "memory");
        unsigned returned = ((unsigned (*)(void))code)();
        if (returned != value) {
            ok = 0;
        }
    }
    const char *message = ok ? "VISIBILITY PASS\n" : "VISIBILITY FAIL\n";
    for (const char *cursor = message; *cursor; ++cursor) {
        while (!(BENCH_UART_REGS->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        }
        BENCH_UART_REGS->tx = *cursor;
    }
    for (;;) {
    }
}
