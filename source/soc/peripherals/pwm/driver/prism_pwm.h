/* PWM driver for prism_pwm_mixed_registers_v1 (docs/peripherals.md#pwm).
 *
 * Every function takes the device's register pointer, such as PRISM_PWM.
 * Channel n (0-31) belongs to timer n / 8. Timers 0-2 tick every
 * PRESCALER + 1 peripheral clocks with a 16-bit period and duties; timer 3
 * ticks every peripheral clock with a 32-bit period and duties. Period and
 * duty writes are staged: prism_pwm_update applies a timer's staged values
 * together, at once for a stopped timer and at the end of the current period
 * for a running one. */
#ifndef PRISM_PWM_H
#define PRISM_PWM_H
#include <stdint.h>
#include "prism_memory_map.h"

#ifdef __cplusplus
extern "C" {
#endif

#define PRISM_PWM_TIMERS 4u
#define PRISM_PWM_CHANNELS_PER_TIMER 8u
#define PRISM_PWM_WIDE_TIMER 3u

/* Stage a timer's period in ticks and, for timers 0-2, its prescaler. The
 * period must be nonzero before prism_pwm_update; timer 3 has no prescaler. */
static inline void prism_pwm_configure_timer(prism_pwm_regs_t *pwm, uint32_t timer, uint32_t prescaler,
                                             uint32_t period)
{
    if (timer == PRISM_PWM_WIDE_TIMER) {
        pwm->timer3_period = period;
    }
    else {
        volatile uint32_t *config = (volatile uint32_t *)((uintptr_t)pwm + PRISM_PWM_TIMER0_CONFIG_OFFSET +
                                                          4u * timer);
        *config = (period << PRISM_PWM_TIMER0_CONFIG_PERIOD_SHIFT) |
            (prescaler & PRISM_PWM_TIMER0_CONFIG_PRESCALER_MASK);
    }
}

/* Stage the ticks channel stays high in each period: 0 gives 0% and a value
 * at or above the period gives 100%, before POLARITY. A halfword store
 * changes one duty of a narrow timer's pair and leaves the other. */
static inline void prism_pwm_set_duty(prism_pwm_regs_t *pwm, uint32_t channel, uint32_t ticks)
{
    uint32_t timer = channel / PRISM_PWM_CHANNELS_PER_TIMER;
    uint32_t index = channel % PRISM_PWM_CHANNELS_PER_TIMER;
    if (timer == PRISM_PWM_WIDE_TIMER) {
        volatile uint32_t *duty = (volatile uint32_t *)((uintptr_t)pwm + PRISM_PWM_TIMER3_DUTY0_OFFSET +
                                                        4u * index);
        *duty = ticks;
    }
    else {
        uintptr_t stride = PRISM_PWM_TIMER1_DUTY01_OFFSET - PRISM_PWM_TIMER0_DUTY01_OFFSET;
        volatile uint16_t *duty = (volatile uint16_t *)((uintptr_t)pwm + PRISM_PWM_TIMER0_DUTY01_OFFSET +
                                                        stride * timer + 2u * index);
        *duty = (uint16_t)ticks;
    }
}

/* Apply the staged values of the timers in mask (bit t is timer t). Waits for
 * each timer's previous update to take effect first: an UPDATE naming a timer
 * with values still pending returns a bus error. */
static inline void prism_pwm_update(prism_pwm_regs_t *pwm, uint32_t timers)
{
    while (pwm->update_pending & timers) {
    }
    pwm->update = timers;
}

/* Turn on exactly the channels in mask, with their pad drivers. */
static inline void prism_pwm_set_channels(prism_pwm_regs_t *pwm, uint32_t channels)
{
    pwm->channel_enable = channels;
}

/* Invert the waveform of the channels in mask. */
static inline void prism_pwm_set_polarity(prism_pwm_regs_t *pwm, uint32_t inverted)
{
    pwm->polarity = inverted;
}

/* Run exactly the timers in mask. A stopped timer drives its enabled
 * channels low. */
static inline void prism_pwm_set_timers(prism_pwm_regs_t *pwm, uint32_t timers)
{
    pwm->timer_enable = timers;
}

/* Return the timers that ended a period since the last call and clear those
 * bits. Call it from pwm_irq_handler before returning. */
static inline uint32_t prism_pwm_take_wraps(prism_pwm_regs_t *pwm)
{
    uint32_t wraps = pwm->irq_pending;
    pwm->irq_pending = wraps;
    return wraps;
}

#ifdef __cplusplus
}
#endif
#endif
