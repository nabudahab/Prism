#include "prism_i2c.h"

/* TODO (user exercise): implement prism_i2c_write_reg.
 *
 * Write one byte to a target's register in a single transaction:
 *
 *   START | addr7 << 1 | 0 (write) | ACK | reg | ACK | val | ACK | STOP
 *
 * Registers (offsets from the device base; i2c points at them):
 *   TX_DATA     (0x00, i2c->tx_data)      byte the next WRITE command sends
 *   COMMAND     (0x08, i2c->command)      one write starts one bus operation:
 *     bit 0 START   send START (or a repeated START), then the WRITE byte
 *     bit 1 STOP    send STOP after the byte
 *     bit 2 WRITE   send TX_DATA and sample the target's acknowledge
 *   STATUS      (0x0c, i2c->status)
 *     bit 0 BUSY    a command is running
 *     bit 1 ACTIVE  the controller owns the bus between START and STOP
 *   IRQ_PENDING (0x1c, i2c->irq_pending)  events of the last command, W1C:
 *     bit 0 DONE, bit 1 NACK, bit 2 TIMEOUT, bit 3 BUS_ERROR, bit 4 ABORTED
 *
 * prism_i2c_command(i2c, command) already clears the events, writes COMMAND,
 * waits for BUSY to clear and turns the events into PRISM_I2C_OK,
 * PRISM_I2C_ENACK or PRISM_I2C_EFAILED. Use prism_i2c_read_reg in
 * prism_i2c.h as the model.
 *
 * Suggested steps:
 *   1. Return PRISM_I2C_EARGUMENT if addr7 > 0x7f, then return the result of
 *      prism_i2c_check_idle if it is not PRISM_I2C_OK.
 *   2. Stage the address byte, (uint32_t)addr7 << 1, in TX_DATA and run
 *      START | WRITE.
 *   3. Stage reg and run WRITE.
 *   4. Stage val and run WRITE | STOP, which ends the transaction.
 *   5. If any step fails, call prism_i2c_abort(i2c) so the bus is released,
 *      and return that step's code. Otherwise return PRISM_I2C_OK.
 *
 * A target that does not answer its address leaves SDA high on the ninth
 * clock, so step 2 returns PRISM_I2C_ENACK. Test the function on a SoC that
 * installs i2c (docs/i2c.md): write a register, read it back with
 * prism_i2c_read_reg and compare. */
int prism_i2c_write_reg(prism_i2c_regs_t *i2c, uint8_t addr7, uint8_t reg, uint8_t val)
{
    (void)i2c;
    (void)addr7;
    (void)reg;
    (void)val;
    return PRISM_I2C_EFAILED;
}
