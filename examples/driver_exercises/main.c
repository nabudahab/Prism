#include <stddef.h>
#include <stdint.h>
#include "prism_drivers.h"

// Call the four driver exercises and report what each did. Until you
// implement them the stubs do nothing: no "UART exercise" line appears, the
// timer check reports an early return, SPI reports 0xff and I2C -3. The I2C
// check runs only on a SoC that installs i2c. Times assume a 100-MHz
// peripheral clock.
#define PERIPHERAL_MHZ 100u

static void put_hex(uint32_t value, unsigned digits)
{
    while (digits--) {
        prism_uart_putc(PRISM_UART, (uint8_t)"0123456789abcdef"[(value >> (4u * digits)) & 0xfu]);
    }
}

int main(void)
{
    static const uint8_t greeting[] = "UART exercise OK\r\n";
    prism_uart_write_blocking(PRISM_UART, greeting, sizeof greeting - 1u);

    uint64_t start = prism_timer_now(PRISM_TIMER);
    prism_timer_delay_us(PRISM_TIMER, 100u, PERIPHERAL_MHZ);
    uint64_t elapsed = prism_timer_now(PRISM_TIMER) - start;
    if (elapsed >= 100u * PERIPHERAL_MHZ) {
        prism_uart_puts(PRISM_UART, "Timer exercise OK\r\n");
    }
    else {
        prism_uart_puts(PRISM_UART, "Timer exercise returned early\r\n");
    }

    // With MOSI jumpered to MISO on the board the byte returns unchanged.
    prism_spi_set_divider(PRISM_SPI, 50u); // 1 MHz SCK
    prism_spi_set_frame_bits(PRISM_SPI, 8u);
    prism_uart_puts(PRISM_UART, "SPI exercise sent 0xa5, received 0x");
    put_hex(prism_spi_transfer_byte(PRISM_SPI, 0xa5u), 2u);
    prism_uart_puts(PRISM_UART, "\r\n");

#ifdef PRISM_I2C
    // Register 0x2d of an ADXL345 at 0x53. On a board with pull-ups and no
    // target the address NACKs (-2); simulation models no target or pull-ups,
    // so the command fails (-3).
    prism_i2c_init(PRISM_I2C, 500u, 500u, 1000000u);
    int result = prism_i2c_write_reg(PRISM_I2C, 0x53u, 0x2du, 0x08u);
    prism_uart_puts(PRISM_UART, "I2C exercise result: ");
    prism_uart_putc(PRISM_UART, result < 0 ? '-' : '+');
    put_hex((uint32_t)(result < 0 ? -result : result), 1u);
    prism_uart_puts(PRISM_UART, "\r\n");
#endif

    prism_uart_puts(PRISM_UART, "Exercises done\r\n");
    prism_uart_flush(PRISM_UART);
    for (;;) {
    }
}
