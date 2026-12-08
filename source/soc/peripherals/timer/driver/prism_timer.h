/* Machine timer driver for prism_timer_registers_v1 (docs/peripherals.md#timer).
 *
 * Every function takes the timer's register pointer, such as PRISM_TIMER.
 * MTIME counts peripheral clocks, so tick counts are independent of the CPU
 * clock. The timer interrupt is high while MTIME >= MTIMECMP and reaches
 * timer_irq_handler on every hart whose mie.MTIE is set. */
#ifndef PRISM_TIMER_H
#define PRISM_TIMER_H
#include <stdint.h>
#include "prism_memory_map.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Read the 64-bit MTIME. Reading high, low, then high again and retrying on a
 * change rejects a low word sampled across a carry into the high word. */
static inline uint64_t prism_timer_now(prism_timer_regs_t *timer)
{
    uint32_t high;
    uint32_t low;
    uint32_t check;
    do {
        high = timer->mtime_high;
        low = timer->mtime_low;
        check = timer->mtime_high;
    } while (high != check);
    return ((uint64_t)high << 32) | low;
}

/* Set MTIMECMP to deadline. Writing the low word to UINT32_MAX first keeps the
 * intermediate value from falling below both the old and new deadlines, so the
 * update raises no early interrupt. A timer_irq_handler acknowledges the
 * interrupt by calling this with a later deadline or prism_timer_disarm. */
static inline void prism_timer_set_deadline(prism_timer_regs_t *timer, uint64_t deadline)
{
    timer->mtimecmp_low = UINT32_MAX;
    timer->mtimecmp_high = (uint32_t)(deadline >> 32);
    timer->mtimecmp_low = (uint32_t)deadline;
}

/* Interrupt after ticks more peripheral clocks. */
static inline void prism_timer_arm_after(prism_timer_regs_t *timer, uint64_t ticks)
{
    prism_timer_set_deadline(timer, prism_timer_now(timer) + ticks);
}

/* Move the deadline to the end of time. MTIMECMP resets to zero, so the
 * interrupt is pending from reset until software arms or disarms the timer. */
static inline void prism_timer_disarm(prism_timer_regs_t *timer)
{
    prism_timer_set_deadline(timer, UINT64_MAX);
}

/* Busy-wait for us microseconds of MTIME. clk_mhz is the peripheral clock in
 * MHz, the rate MTIME counts at. Defined in prism_timer.c as a user exercise. */
void prism_timer_delay_us(prism_timer_regs_t *timer, uint32_t us, uint32_t clk_mhz);

#ifdef __cplusplus
}
#endif
#endif
