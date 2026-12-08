#include "prism_spi.h"

/* TODO (user exercise): implement prism_spi_transfer_byte.
 *
 * SPI is full duplex: while the controller shifts tx_byte out on MOSI, it
 * shifts the device's reply in from MISO. Return the received byte.
 *
 * Registers (offsets from the device base; spi points at them):
 *   DATA   (0x00, spi->data)
 *     write  bits 7:0 start one frame that sends this byte, MSB first
 *     read   the frame received during the last exchange; clears RX_VALID
 *   STATUS (0x04, spi->status)
 *     bit 0 BUSY      1 while a frame runs
 *     bit 1 RX_VALID  set when a frame completes; cleared by a DATA read or write
 *   CONFIG (0x18, spi->config)
 *     bits 3:0 FRAME_BITS  must be 8 for this function (the reset value)
 *
 * Suggested steps:
 *   1. Write tx_byte to spi->data. The frame starts at once.
 *   2. Wait until STATUS.RX_VALID is set: poll
 *      (spi->status & PRISM_SPI_STATUS_RX_VALID_MASK).
 *   3. Read spi->data and return its low eight bits.
 * The controller also stalls a DATA read until BUSY clears, so step 2 is
 * optional on this hardware; polling RX_VALID shows the protocol and keeps the
 * CPU off the bus during the frame.
 *
 * prism_spi_transfer calls this function for each byte, with chip select held
 * low around the whole buffer. Test it on the board with MOSI jumpered to MISO
 * (Pmod JA contacts 3 and 4): every byte should come back unchanged. */
uint8_t prism_spi_transfer_byte(prism_spi_regs_t *spi, uint8_t tx_byte)
{
    (void)spi;
    (void)tx_byte;
    return 0xffu;
}
