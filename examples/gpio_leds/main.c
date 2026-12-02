#include <stdint.h>
#include "prism_memory_map.h"
#include "riscv.h"
#include "trap.h"

// Walk one lit LED across GPIO A's eight outputs using timer interrupts. The
// supplied board system routes GPIO A output n to LED n. LED_HOLD_TICKS counts
// peripheral-clock ticks (0.25 s at 100 MHz by default).
#ifndef LED_HOLD_TICKS
#define LED_HOLD_TICKS 25000000u
#endif

static unsigned node;

static void rearm_timer(void)
{
    // Retry a split RV32 timer read if its high half rolls over.
    uint32_t high;
    uint32_t low;
    uint32_t check;
    do {
        high = PRISM_TIMER->mtime_high;
        low = PRISM_TIMER->mtime_low;
        check = PRISM_TIMER->mtime_high;
    } while (high != check);
    uint64_t deadline = (((uint64_t)high << 32) | low) + LED_HOLD_TICKS;
    // Split RV32 stores must not transiently install an earlier deadline.
    PRISM_TIMER->mtimecmp_low = UINT32_MAX;
    PRISM_TIMER->mtimecmp_high = (uint32_t)(deadline >> 32);
    PRISM_TIMER->mtimecmp_low = (uint32_t)deadline;
}

static void display_node(void)
{
    // Unselected pins drive LOW.
    PRISM_GPIO_A->output = 1u << node;
}

// Strong application definition replaces the runtime's weak timer default.
// Return normally: the common entry preserves registers and executes MRET.
void timer_irq_handler(void)
{
    node = (node + 1) & 7;
    display_node();
    // Moving mtimecmp above mtime clears the timer IRQ level before return.
    rearm_timer();
}

int main(void)
{
    // Load safe values before enabling the output pads.
    PRISM_GPIO_A->output = 0;
    PRISM_GPIO_A->output_enable = 0xffu;
    display_node();
    rearm_timer(); // clear the reset-pending level before enabling interrupts
    // The timer uses the machine timer cause, bypassing the external controller.
    // mie selects its cause; mstatus.MIE (bit 3) allows global trap entry.
    csr_set(mie, UINT32_C(1) << IRQ_TIMER);
    csr_set(mstatus, 8);
    for (;;) {
        wfi();
    }
}
