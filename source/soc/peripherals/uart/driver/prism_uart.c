#include "prism_uart.h"

/* TODO (user exercise): implement prism_uart_write_blocking.
 *
 * Send buf[0] through buf[len - 1] in order and return after the TX register
 * has accepted the last byte. len = 0 sends nothing.
 *
 * Registers (offsets from the device base; uart points at them):
 *   STATUS (0x08, uart->status)
 *     bit 0 TX_READY  1 when no frame is being sent, so a TX write starts at once
 *     bit 1 RX_VALID  receiver side; leave it alone here
 *   TX     (0x00, uart->tx)
 *     bits 7:0        writing a byte starts its 8N1 frame: a start bit, eight data
 *                     bits least-significant first, then a stop bit
 *
 * TX_READY falls when a TX write starts a frame and rises when the stop bit
 * ends, so for each byte: wait while (uart->status & PRISM_UART_STATUS_TX_READY_MASK)
 * is zero, then write the byte to uart->tx. A TX write during a frame stalls
 * the store until that frame ends, so skipping the poll still sends every byte
 * but holds the CPU in a bus wait instead of in your loop.
 *
 * Write it with the registers directly rather than prism_uart_putc, then check
 * it in simulation: send "Hello\r\n" from main and run
 * make sim configs/duo.toml APP=<your ELF> EXPECT=Hello
 * At 115200 baud each byte takes about 87 us; the boot service has already
 * set DIVIDER. */
void prism_uart_write_blocking(prism_uart_regs_t *uart, const uint8_t *buf, size_t len)
{
    (void)uart;
    (void)buf;
    (void)len;
}
