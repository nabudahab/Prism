#include <stdint.h>
#include "prism_drivers.h"
#include "riscv.h"
#include "trap.h"

// Print through the UART driver, light GPIO A, start a 20-kHz PWM wave on
// channel 0 and count three timer interrupts. Needs uart, gpio_a, pwm and
// timer, as configs/duo.toml installs them; the timer counts a 100-MHz
// peripheral clock.
#define TICK_CLOCKS 100000u // 1 ms at 100 MHz

static volatile uint32_t ticks;

void timer_irq_handler(void)
{
    // A later deadline acknowledges the interrupt.
    prism_timer_arm_after(PRISM_TIMER, TICK_CLOCKS);
    prism_gpio_toggle(PRISM_GPIO_A, 1u);
    ++ticks;
}

int main(void)
{
    prism_uart_puts(PRISM_UART, "Prism drivers\r\n");
    prism_gpio_write(PRISM_GPIO_A, 0);
    prism_gpio_set_outputs(PRISM_GPIO_A, 0xffu);
    prism_gpio_set(PRISM_GPIO_A, 0x80u);

    // 100 MHz / 5000 ticks = 20 kHz; 1250 high ticks = 25% duty.
    prism_pwm_set_timers(PRISM_PWM, 0);
    prism_pwm_configure_timer(PRISM_PWM, 0, 0, 5000u);
    prism_pwm_set_duty(PRISM_PWM, 0, 1250u);
    prism_pwm_update(PRISM_PWM, 1u);
    prism_pwm_set_channels(PRISM_PWM, 1u);
    prism_pwm_set_timers(PRISM_PWM, 1u);

    prism_timer_arm_after(PRISM_TIMER, TICK_CLOCKS);
    csr_set(mie, UINT32_C(1) << IRQ_TIMER);
    csr_set(mstatus, PRISM_MSTATUS_MIE);
    while (ticks < 3u) {
        wfi();
    }
    csr_clear(mie, UINT32_C(1) << IRQ_TIMER);
    prism_timer_disarm(PRISM_TIMER);

    prism_uart_puts(PRISM_UART, "Timer ticks: 3\r\n");
    prism_uart_flush(PRISM_UART);
    for (;;) {
        wfi();
    }
}
