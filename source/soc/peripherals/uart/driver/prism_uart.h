/* UART driver for prism_uart_registers_v1 (docs/peripherals.md#uart).
 *
 * Every function takes the device's register pointer, such as PRISM_UART.
 * The blocking calls poll without a bound; a stopped peripheral clock hangs
 * them. The receiver holds one byte, so read it before the next frame ends or
 * STATUS.OVERRUN records the dropped byte. */
#ifndef PRISM_UART_H
#define PRISM_UART_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "prism_memory_map.h"

#ifdef __cplusplus
extern "C" {
#endif

#define PRISM_UART_ERRORS (PRISM_UART_STATUS_OVERRUN_MASK | PRISM_UART_STATUS_FRAME_ERROR_MASK)

/* Set DIVIDER to the nearest whole number of peripheral clocks per bit.
 * Call it while TX_READY is set and no frame is arriving; the hardware stores
 * values below 8 as 8. The boot service already sets 115200 baud. */
static inline void prism_uart_set_baud(prism_uart_regs_t *uart, uint32_t peripheral_hz, uint32_t baud)
{
    uart->divider = (peripheral_hz + baud / 2u) / baud;
}

/* Send one byte, waiting for the previous frame to finish first. */
static inline void prism_uart_putc(prism_uart_regs_t *uart, uint8_t byte)
{
    while (!(uart->status & PRISM_UART_STATUS_TX_READY_MASK)) {
    }
    uart->tx = byte;
}

/* Send one byte only if the transmitter is idle; returns whether it was sent.
 * Use it from an interrupt handler, which must not wait. */
static inline bool prism_uart_try_putc(prism_uart_regs_t *uart, uint8_t byte)
{
    if (!(uart->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        return false;
    }
    uart->tx = byte;
    return true;
}

/* Send a NUL-terminated string with prism_uart_putc. */
static inline void prism_uart_puts(prism_uart_regs_t *uart, const char *text)
{
    while (*text) {
        prism_uart_putc(uart, (uint8_t)*text++);
    }
}

/* Wait until the last frame's stop bit has left the TX pin. */
static inline void prism_uart_flush(prism_uart_regs_t *uart)
{
    while (!(uart->status & PRISM_UART_STATUS_TX_READY_MASK)) {
    }
}

/* Consume the held byte into *byte if RX holds one; returns whether it did. */
static inline bool prism_uart_try_getc(prism_uart_regs_t *uart, uint8_t *byte)
{
    if (!(uart->status & PRISM_UART_STATUS_RX_VALID_MASK)) {
        return false;
    }
    *byte = (uint8_t)uart->rx;
    return true;
}

/* Wait for a received byte and consume it. */
static inline uint8_t prism_uart_getc(prism_uart_regs_t *uart)
{
    uint8_t byte;
    while (!prism_uart_try_getc(uart, &byte)) {
    }
    return byte;
}

/* Return the OVERRUN and FRAME_ERROR bits that are set and clear them. */
static inline uint32_t prism_uart_take_errors(prism_uart_regs_t *uart)
{
    uint32_t errors = uart->status & PRISM_UART_ERRORS;
    uart->status = errors;
    return errors;
}

/* Choose the PRISM_UART_IRQ_ENABLE_*_MASK events that raise the UART interrupt.
 * A handler consumes RX to clear RX_VALID, and writes IRQ_PENDING bits back to
 * clear TX_COMPLETE, OVERRUN and FRAME_ERROR. */
static inline void prism_uart_set_irq_enable(prism_uart_regs_t *uart, uint32_t events)
{
    uart->irq_enable = events;
}

/* Send len bytes from buf, polling STATUS.TX_READY before each TX write.
 * Defined in prism_uart.c as a user exercise. */
void prism_uart_write_blocking(prism_uart_regs_t *uart, const uint8_t *buf, size_t len);

#ifdef __cplusplus
}
#endif
#endif
