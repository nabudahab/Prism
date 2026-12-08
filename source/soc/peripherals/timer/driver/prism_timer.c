#include "prism_timer.h"

/* TODO (user exercise): implement prism_timer_delay_us.
 *
 * Return once at least us microseconds have passed, measured with MTIME.
 * MTIME counts every peripheral clock, so one microsecond is clk_mhz ticks
 * (100 ticks at the supplied 100-MHz peripheral clock).
 *
 * Registers (offsets from the device base; timer points at them):
 *   MTIME_LOW     (0x00, timer->mtime_low)      low 32 bits of the running count
 *   MTIME_HIGH    (0x04, timer->mtime_high)     high 32 bits of the running count
 *   MTIMECMP_LOW  (0x08, timer->mtimecmp_low)   low 32 bits of the interrupt deadline
 *   MTIMECMP_HIGH (0x0c, timer->mtimecmp_high)  high 32 bits of the interrupt deadline
 *
 * Suggested steps:
 *   1. Compute the tick count as a 64-bit product, (uint64_t)us * clk_mhz;
 *      a 32-bit product overflows after about 43 seconds at 100 MHz.
 *   2. Read the start time with prism_timer_now(timer), which reads the two
 *      halves high/low/high so a carry between the reads cannot tear the value.
 *   3. Poll prism_timer_now until now - start >= ticks. The unsigned difference
 *      stays correct across a 64-bit wrap.
 *
 * This version leaves MTIMECMP alone, so a timer interrupt the application
 * armed still fires. As an extension, arm MTIMECMP at start + ticks with
 * prism_timer_set_deadline and sleep with wfi() between checks; that version
 * needs mie.MTIE and owns the timer interrupt while it waits.
 *
 * Check it in simulation by printing before and after a delay and comparing
 * prism_timer_now readings, or by toggling a GPIO pin around the call. */
void prism_timer_delay_us(prism_timer_regs_t *timer, uint32_t us, uint32_t clk_mhz)
{
    (void)timer;
    (void)us;
    (void)clk_mhz;
}
