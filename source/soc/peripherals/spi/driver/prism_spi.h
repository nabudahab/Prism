/* SPI driver for the DATA-frame registers of prism_spi_registers_v1
 * (docs/peripherals.md#spi). QSPI segments use the SEGMENT_* registers
 * directly (docs/qspi.md).
 *
 * Every function takes the controller's register pointer, such as PRISM_SPI.
 * Frames use SPI mode 0, most significant bit first. Chip select is low while
 * a frame runs or while CS_HOLD is set. DATA reads and writes wait in the
 * bus while a frame runs, so a write followed by a read returns that frame's
 * received bits. */
#ifndef PRISM_SPI_H
#define PRISM_SPI_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "prism_memory_map.h"

#ifdef __cplusplus
extern "C" {
#endif

/* SCK = f_peripheral / (2 * divider). Keep divider at or above the board's
 * min_divider; writing zero stores 1. */
static inline void prism_spi_set_divider(prism_spi_regs_t *spi, uint32_t divider)
{
    spi->divider = divider;
}

/* Bits per DATA frame: 8, 9 or 10. The hardware ignores other values. */
static inline void prism_spi_set_frame_bits(prism_spi_regs_t *spi, uint32_t bits)
{
    spi->config = bits;
}

/* Hold chip select low across frames, as a multi-byte command needs; release
 * it after the last frame. */
static inline void prism_spi_hold_cs(prism_spi_regs_t *spi, bool hold)
{
    spi->cs_hold = hold ? PRISM_SPI_CS_HOLD_ENABLE_MASK : 0u;
}

static inline bool prism_spi_busy(prism_spi_regs_t *spi)
{
    return (spi->status & PRISM_SPI_STATUS_BUSY_MASK) != 0;
}

/* Exchange one byte: send tx_byte while receiving the byte the device returns.
 * Needs 8-bit frames. Defined in prism_spi.c as a user exercise. */
uint8_t prism_spi_transfer_byte(prism_spi_regs_t *spi, uint8_t tx_byte);

/* Exchange len bytes with chip select held low for the whole transfer.
 * tx may be NULL to send 0xff; rx may be NULL to discard received bytes. */
static inline void prism_spi_transfer(prism_spi_regs_t *spi, const uint8_t *tx, uint8_t *rx, size_t len)
{
    prism_spi_hold_cs(spi, true);
    for (size_t index = 0; index < len; ++index) {
        uint8_t received = prism_spi_transfer_byte(spi, tx ? tx[index] : 0xffu);
        if (rx) {
            rx[index] = received;
        }
    }
    prism_spi_hold_cs(spi, false);
}

/* Return the COMPLETE and SEGMENT_COMPLETE events that are set and clear them.
 * Call it from spi_irq_handler before returning. */
static inline uint32_t prism_spi_take_events(prism_spi_regs_t *spi)
{
    uint32_t events = spi->irq_pending;
    spi->irq_pending = events;
    return events;
}

#ifdef __cplusplus
}
#endif
#endif
