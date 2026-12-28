#include <stdint.h>
#include "prism_memory_map.h"
#include "soc_bench_bindings.h"
// Uploaded application for the UART loader checks. Sends APP_TAG once if its
// initialized data arrived intact and its BSS was cleared, otherwise 'X'.
// On a tile array, hart 1 executes uploaded code and publishes its result
// through the coherent data caches before hart 0 sends the tag.
// Offsets: 8 STATUS (bit 0 TX_READY), 0 TX.
#ifndef APP_TAG
#define APP_TAG 65
#endif
#ifndef INITIAL_VALUE
#define INITIAL_VALUE 0x13579bdfu
#endif
static volatile uint32_t initialized = INITIAL_VALUE;
static volatile uint32_t cleared;
#define UART(offset) (*(volatile uint32_t *)(BENCH_BOOT_UART_BASE + (offset)))

#if PRISM_HART_COUNT > 1
#include "trap.h"
static volatile uint32_t worker_result;

static void uploaded_worker(uint32_t arg)
{
    worker_result = initialized ^ arg;
}

void software_irq_handler(void)
{
    uploaded_worker(APP_TAG);
}
#endif

int main(void)
{
    unsigned ok = initialized == INITIAL_VALUE && cleared == 0;
    cleared = APP_TAG;
#if PRISM_HART_COUNT > 1
    prism_wake_hart(1);
    while (worker_result != (INITIAL_VALUE ^ APP_TAG)) {
    }
#endif
    while (!(UART(8) & 1)) {
    }
    UART(0) = ok ? APP_TAG : 'X';
    for (;;) {
    }
}
