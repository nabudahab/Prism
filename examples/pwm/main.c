#include <stdint.h>
#include "prism_memory_map.h"

// Configure four frequency groups from a 100-MHz peripheral clock.
// Channels reach pads only through the system manifest's [board.pins], e.g.
// jb = { output = "mcu.pwm_out", enable = "mcu.pwm_oe", source_bit = 8, width = 8 }.
int main(void)
{
    PRISM_PWM->channel_enable = 0;
    PRISM_PWM->timer_enable = 0;
    PRISM_PWM->polarity = 0;

    // 20 kHz = 100 MHz / (1 * 5000); channels 0..2 use 25/50/75% duty.
    PRISM_PWM->timer0_config = 5000u << PRISM_PWM_TIMER0_CONFIG_PERIOD_SHIFT;
    PRISM_PWM->timer0_duty01 = 1250u | (2500u << PRISM_PWM_TIMER0_DUTY01_DUTY1_SHIFT);
    PRISM_PWM->timer0_duty23 = 3750;

    // 1 kHz = 100 MHz / (2 * 50000); channel 8 uses 50% duty.
    PRISM_PWM->timer1_config = (50000u << PRISM_PWM_TIMER1_CONFIG_PERIOD_SHIFT) | 1u;
    PRISM_PWM->timer1_duty01 = 25000;

    // A 1-us tick gives a 20-ms frame and a 1.5-ms pulse on channel 16.
    PRISM_PWM->timer2_config = (20000u << PRISM_PWM_TIMER2_CONFIG_PERIOD_SHIFT) | 99u;
    PRISM_PWM->timer2_duty01 = 1500;

    // The wide timer gives a 1-Hz frame with a 10-us pulse on channel 24.
    // DUTY=PERIOD keeps channel 31 continuously high, including at wrap.
    PRISM_PWM->timer3_period = 100000000;
    PRISM_PWM->timer3_duty0 = 1000;
    PRISM_PWM->timer3_duty7 = 100000000;

    // Stopped timers apply snapshots immediately; one write starts all phases.
    PRISM_PWM->update = PRISM_PWM_UPDATE_TIMERS_MASK;
    PRISM_PWM->channel_enable = UINT32_C(0x81010107);
    PRISM_PWM->timer_enable = PRISM_PWM_TIMER_ENABLE_TIMERS_MASK;
    for (;;) {
    }
}
