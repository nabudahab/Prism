#include <stdint.h>
#include "prism_memory_map.h"
#include "riscv.h"

// ROM-loaded Hazard3 application: the MISA bits for I, M, A and C, A
// read/modify/write and local reservations in RAM. The compiler's
// package-derived -march also emits compressed instructions. Prints NATIVE PASS
// only after every result matches.
static volatile uint32_t cell = 41;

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
    // MISA bits I, M, A and C must agree with the exported compiler ISA.
    unsigned ok = (csr_read(misa) & 0x1105) == 0x1105 && previous == 41 &&
        reserved == 48 && success == 0 && failure != 0 && cell == 99;
    const char *message = ok ? "NATIVE PASS\n" : "NATIVE FAIL\n";
    for (const char *cursor = message; *cursor; ++cursor) {
        while (!(PRISM_UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        }
        PRISM_UART->tx = *cursor;
    }
    for (;;) {
    }
}
