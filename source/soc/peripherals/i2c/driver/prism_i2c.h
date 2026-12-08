/* I2C controller driver for prism_i2c32_registers_v1 (docs/i2c.md).
 *
 * Every function takes the controller's register pointer, such as PRISM_I2C.
 * The caller owns the bus from START to STOP: one controller per bus and one
 * program at a time per transaction. Functions return PRISM_I2C_OK (0) or a
 * negative PRISM_I2C_E* code; after any failure the controller is idle with
 * ACTIVE clear and RX_DATA empty, so the caller can retry at once. A target
 * that holds a wire low still needs prism_i2c_recover. */
#ifndef PRISM_I2C_H
#define PRISM_I2C_H
#include <stddef.h>
#include <stdint.h>
#include "prism_memory_map.h"

#ifdef __cplusplus
extern "C" {
#endif

#define PRISM_I2C_OK 0
#define PRISM_I2C_EBUSY (-1)     /* BUSY, ACTIVE or an unread byte before the transaction */
#define PRISM_I2C_ENACK (-2)     /* a target left SDA high on an address or data byte */
#define PRISM_I2C_EFAILED (-3)   /* timeout, bus error, abort or a stalled controller */
#define PRISM_I2C_EARGUMENT (-4)

/* IRQ_PENDING bits 4:0: DONE, NACK, TIMEOUT, BUS_ERROR, ABORTED. */
#define PRISM_I2C_ALL_EVENTS 0x1fu
/* STATUS polls per command. Each poll completes on a peripheral clock edge, so
 * 2,000,000 polls outlast the reset TIMEOUT of 1,000,000 clocks. Raise it with
 * a longer TIMEOUT. */
#define PRISM_I2C_POLL_LIMIT 2000000u

/* Stop any transaction, discard a held byte and events, mask the interrupt,
 * then set the SCL phase lengths and per-command deadline in peripheral
 * clocks. 500/500/1000000 targets 100 kHz with a 10-ms deadline at 100 MHz. */
static inline void prism_i2c_init(prism_i2c_regs_t *i2c, uint32_t low_cycles, uint32_t high_cycles,
                                  uint32_t timeout_cycles)
{
    i2c->command = PRISM_I2C_COMMAND_ABORT_MASK;
    (void)i2c->rx_data;
    i2c->irq_enable = 0;
    i2c->irq_pending = PRISM_I2C_ALL_EVENTS;
    i2c->divider = (high_cycles << PRISM_I2C_DIVIDER_HIGH_CYCLES_SHIFT) |
        (low_cycles & PRISM_I2C_DIVIDER_LOW_CYCLES_MASK);
    i2c->timeout = timeout_cycles;
}

/* Release both lines at once and discard a byte a READ published before the
 * failure; ABORT preserves RX_DATA. */
static inline void prism_i2c_abort(prism_i2c_regs_t *i2c)
{
    i2c->command = PRISM_I2C_COMMAND_ABORT_MASK;
    (void)i2c->rx_data;
}

/* Issue one COMMAND value (PRISM_I2C_COMMAND_*_MASK bits) and wait for BUSY
 * to clear. Stage TX_DATA before a WRITE. Returns PRISM_I2C_OK when the
 * command ended with DONE alone; on failure it returns without aborting. */
static inline int prism_i2c_command(prism_i2c_regs_t *i2c, uint32_t command)
{
    i2c->irq_pending = PRISM_I2C_ALL_EVENTS;
    i2c->command = command;
    for (uint32_t poll = 0; poll < PRISM_I2C_POLL_LIMIT; ++poll) {
        if (!(i2c->status & PRISM_I2C_STATUS_BUSY_MASK)) {
            uint32_t events = i2c->irq_pending;
            if (events == PRISM_I2C_IRQ_PENDING_DONE_MASK) {
                return PRISM_I2C_OK;
            }
            if (events & PRISM_I2C_IRQ_PENDING_NACK_MASK) {
                return PRISM_I2C_ENACK;
            }
            return PRISM_I2C_EFAILED;
        }
    }
    return PRISM_I2C_EFAILED;
}

/* Fail with PRISM_I2C_EBUSY unless the controller is idle, owns no bus and
 * holds no unread byte; prism_i2c_init clears that state. */
static inline int prism_i2c_check_idle(prism_i2c_regs_t *i2c)
{
    uint32_t state = PRISM_I2C_STATUS_BUSY_MASK | PRISM_I2C_STATUS_ACTIVE_MASK |
        PRISM_I2C_STATUS_RX_VALID_MASK;
    return (i2c->status & state) ? PRISM_I2C_EBUSY : PRISM_I2C_OK;
}

/* Read count bytes starting at target register reg of the device at addr7:
 * START, address+W, reg, repeated START, address+R, then count READs with
 * the last NACKed and followed by STOP. */
static inline int prism_i2c_read_reg(prism_i2c_regs_t *i2c, uint8_t addr7, uint8_t reg, uint8_t *dst,
                                     size_t count)
{
    int result;
    if (addr7 > 0x7fu || dst == NULL || count == 0) {
        return PRISM_I2C_EARGUMENT;
    }
    result = prism_i2c_check_idle(i2c);
    if (result != PRISM_I2C_OK) {
        return result;
    }
    i2c->tx_data = (uint32_t)addr7 << 1;
    result = prism_i2c_command(i2c, PRISM_I2C_COMMAND_START_MASK | PRISM_I2C_COMMAND_WRITE_MASK);
    if (result == PRISM_I2C_OK) {
        i2c->tx_data = reg;
        result = prism_i2c_command(i2c, PRISM_I2C_COMMAND_WRITE_MASK);
    }
    if (result == PRISM_I2C_OK) {
        i2c->tx_data = ((uint32_t)addr7 << 1) | 1u;
        result = prism_i2c_command(i2c, PRISM_I2C_COMMAND_START_MASK | PRISM_I2C_COMMAND_WRITE_MASK);
    }
    for (size_t index = 0; result == PRISM_I2C_OK && index < count; ++index) {
        uint32_t command = PRISM_I2C_COMMAND_READ_MASK;
        if (index == count - 1) {
            command |= PRISM_I2C_COMMAND_NACK_MASK | PRISM_I2C_COMMAND_STOP_MASK;
        }
        result = prism_i2c_command(i2c, command);
        if (result == PRISM_I2C_OK && !(i2c->status & PRISM_I2C_STATUS_RX_VALID_MASK)) {
            result = PRISM_I2C_EFAILED;
        }
        if (result == PRISM_I2C_OK) {
            dst[index] = (uint8_t)i2c->rx_data;
        }
    }
    if (result != PRISM_I2C_OK) {
        prism_i2c_abort(i2c);
    }
    return result;
}

/* Clock nine SCL pulses and a STOP to free a target that holds SDA low.
 * Call it while BUSY is clear. */
static inline int prism_i2c_recover(prism_i2c_regs_t *i2c)
{
    int result = prism_i2c_command(i2c, PRISM_I2C_COMMAND_RECOVER_MASK);
    if (result != PRISM_I2C_OK) {
        prism_i2c_abort(i2c);
    }
    return result;
}

/* Write val to target register reg of the device at addr7 in one
 * transaction. Defined in prism_i2c.c as a user exercise. */
int prism_i2c_write_reg(prism_i2c_regs_t *i2c, uint8_t addr7, uint8_t reg, uint8_t val);

#ifdef __cplusplus
}
#endif
#endif
