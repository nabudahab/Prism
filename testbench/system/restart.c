#include <stdint.h>
#include "prism_memory_map.h"
#include "soc_bench_bindings.h"

#ifndef APP_TAG
#define APP_TAG 65 // ASCII A
#endif

static volatile uint32_t initialized = APP_TAG;
static volatile uint32_t cleared;
// UART offsets: 8 STATUS (bit 0 TX_READY), 0 TX.
#define UART(offset) (*(volatile uint32_t *)(BENCH_BOOT_UART_BASE + (offset)))

static uint32_t cycle(void) {
    uint32_t value;
    __asm__ volatile("csrr %0,mcycle" : "=r"(value));
    return value;
}

static void send_byte(uint8_t value) {
    while (!(UART(8) & 1)) {
    }
    UART(0) = value;
}

int main(void) {
    uint32_t start = cycle();
    __asm__ volatile("nop; nop; nop; nop; nop");
    uint32_t finish = cycle();
    unsigned value;
    if (cleared == 0 && finish != start) {
        value = initialized == APP_TAG ? APP_TAG : 'r';
    }
    else {
        value = 'X';
    }
    initialized = APP_TAG + 1;
    cleared = 1;
    send_byte((uint8_t)value);
    // The broadcast application runs on both targets. The host knows
    // which boot service supplied the second word of each target's ROM.
    uint32_t word = *(volatile uint32_t *)(PRISM_BOOT_ROM_BASE + 4);
    for (unsigned shift = 0; shift < 32; shift += 8) {
        send_byte((uint8_t)(word >> shift));
    }
    for (;;) {
    }
}
