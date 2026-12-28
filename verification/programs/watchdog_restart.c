#include <stdint.h>
#include "prism_memory_map.h"
#include "soc_bench_bindings.h"
#include "riscv.h"

#define BENCH_GPIO ((prism_gpio_regs_t *)(uintptr_t)BENCH_GPIO_BASE)
#define BENCH_WATCHDOG ((prism_watchdog_regs_t *)(uintptr_t)BENCH_WATCHDOG_BASE)

static volatile uint32_t initialized = UINT32_C(0x12345678);
static volatile uint32_t cleared;

static void fail(void)
{
    BENCH_GPIO->output = 0xee;
    for (;;) {
        nop();
    }
}

int main(void)
{
    // The bench reserves scratch 4 KiB below RAM top, beyond this small image
    // and 2 KiB below the ROM stack. Reset preserves it across entries.
    volatile uint32_t *entries = (void *)(PRISM_RAM_BASE + PRISM_RAM_BYTES - 4096);
    uint32_t cause = BENCH_WATCHDOG->reset_cause;
    if (initialized != UINT32_C(0x12345678) || cleared != 0 ||
            BENCH_UART_REGS->divider != (*entries == 2 ? 640u : 868u) || csr_read(mie) != 0 ||
            (csr_read(mstatus) & 8) != 0 || BENCH_WATCHDOG->control != 0 ||
            BENCH_IRQ_REGS->enable != 0) {
        fail();
    }
    if ((*entries == 0 && cause != 0) || (*entries != 0 && cause != 1)) {
        fail();
    }
    BENCH_WATCHDOG->reset_cause = PRISM_WATCHDOG_RESET_CAUSE_WATCHDOG_MASK;
    if (BENCH_WATCHDOG->reset_cause != 0) {
        fail();
    }
    ++*entries;
    BENCH_GPIO->output = *entries;
    initialized = 0xbad;
    cleared = 0xbad;
    // The second reset preserves an active UART frame through ROM startup.
    BENCH_WATCHDOG->timeout = *entries == 2 ? 200u : 2000u;
    if (*entries == 2) {
        BENCH_WATCHDOG->exempt[PRISM_WATCHDOG_EXEMPT_WORD(BENCH_UART_EXEMPT)] =
            PRISM_WATCHDOG_EXEMPT_MASK(BENCH_UART_EXEMPT);
        BENCH_UART_REGS->divider = 640; // 6.4 us per bit at 100 MHz
        BENCH_UART_REGS->tx = 0xa5;
    }
    // A third expiry checks invalid-header fallback after the frame finishes.
    if (*entries == 3) {
        while (!(BENCH_UART_REGS->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        }
        BENCH_WATCHDOG->exempt[PRISM_WATCHDOG_EXEMPT_WORD(BENCH_UART_EXEMPT)] = 0;
        *(volatile uint32_t *)(uintptr_t)PRISM_RAM_BASE = 0;
    }
    fence();
    BENCH_WATCHDOG->control = PRISM_WATCHDOG_CONTROL_ENABLE_MASK |
        PRISM_WATCHDOG_CONTROL_RESET_ENABLE_MASK;
    for (;;) {
        nop();
    }
}
