#include <stddef.h>
#include <stdint.h>

// Polling register read for a caller with exclusive access to this controller.
// Pass the generated SoC I2C base. The caller supplies uncached device mappings
// and orders MMIO as required by its execution environment.
// The enum mirrors the register description so this file builds without a
// generated header; prism_memory_map.h supplies the same offsets and masks as
// PRISM_I2C_* for SoC firmware.
enum {
    I2C_TX_DATA = 0x00,
    I2C_RX_DATA = 0x04,
    I2C_COMMAND = 0x08,
    I2C_STATUS = 0x0c,
    I2C_DIVIDER = 0x10,
    I2C_TIMEOUT = 0x14,
    I2C_IRQ_ENABLE = 0x18,
    I2C_IRQ_PENDING = 0x1c,
    I2C_START = 1,
    I2C_STOP = 2,
    I2C_WRITE = 4,
    I2C_READ = 8,
    I2C_NACK = 16,
    I2C_ABORT = 64,
    I2C_BUSY = 1,
    I2C_ACTIVE = 2,
    I2C_RX_VALID = 4,
    I2C_DONE = 1,
    I2C_FAILURES = 30, // IRQ_PENDING NACK | TIMEOUT | BUS_ERROR | ABORTED
    I2C_ALL_EVENTS = 31, // IRQ_PENDING bits 4:0
    // STATUS reads per command. Each read completes on a peripheral clock
    // edge, so 2,000,000 reads outlast the default 1,000,000-clock TIMEOUT.
    I2C_POLL_LIMIT = 2000000
};

static volatile uint32_t *i2c_register(uintptr_t base, unsigned int offset) {
    return (volatile uint32_t *)(base + offset);
}

static int i2c_command(uintptr_t base, uint32_t command) {
    *i2c_register(base, I2C_IRQ_PENDING) = I2C_ALL_EVENTS;
    *i2c_register(base, I2C_COMMAND) = command;
    // The hardware deadline counts peripheral clocks; this independent bound
    // also terminates polling if readable status fails to make progress.
    for (unsigned int poll = 0; poll < I2C_POLL_LIMIT; poll++) {
        uint32_t status = *i2c_register(base, I2C_STATUS);
        if ((status & I2C_BUSY) == 0) {
            uint32_t pending = *i2c_register(base, I2C_IRQ_PENDING);
            if ((pending & I2C_FAILURES) != 0 || (pending & I2C_DONE) == 0) {
                return -1;
            }
            return 0;
        }
    }
    return -1;
}

// Configure a 100-MHz peripheral clock for nominal 100-kHz transfers.
// Synchronizer and phase-transition cycles extend the wire period.
void prism_i2c_init_100mhz(uintptr_t base) {
    *i2c_register(base, I2C_COMMAND) = I2C_ABORT;
    // ABORT preserves RX_DATA; initialization discards the holding byte.
    (void)*i2c_register(base, I2C_RX_DATA);
    *i2c_register(base, I2C_IRQ_ENABLE) = 0;
    *i2c_register(base, I2C_IRQ_PENDING) = I2C_ALL_EVENTS;
    // HIGH_CYCLES = LOW_CYCLES = 500: 1000 clocks per bit, nominally 100 kHz.
    *i2c_register(base, I2C_DIVIDER) = (500u << 16) | 500u;
    *i2c_register(base, I2C_TIMEOUT) = 1000000u; // 10 ms at 100 MHz
}

// Read count consecutive bytes after writing an 8-bit target register index.
// Returns zero on success and -1 on failure. An invalid argument, or a
// controller that is BUSY, ACTIVE or holds an unread RX byte, fails before any
// bus operation; prism_i2c_init_100mhz clears that controller state. Any later
// failure issues ABORT, which releases the controller's drive requests, then
// discards any received byte, so the caller can retry at once. A target holding
// a wire low still requires bus recovery or reset.
int prism_i2c_register_read(uintptr_t base, uint8_t address7, uint8_t target_register,
                            uint8_t *destination, size_t count) {
    if (address7 > 0x7f || destination == NULL || count == 0) {
        return -1;
    }
    if ((*i2c_register(base, I2C_STATUS) & (I2C_BUSY | I2C_ACTIVE | I2C_RX_VALID)) != 0) {
        return -1;
    }
    *i2c_register(base, I2C_TX_DATA) = (uint32_t)address7 << 1;
    if (i2c_command(base, I2C_START | I2C_WRITE) != 0) {
        goto failure;
    }
    *i2c_register(base, I2C_TX_DATA) = target_register;
    if (i2c_command(base, I2C_WRITE) != 0) {
        goto failure;
    }
    *i2c_register(base, I2C_TX_DATA) = ((uint32_t)address7 << 1) | 1u;
    if (i2c_command(base, I2C_START | I2C_WRITE) != 0) {
        goto failure;
    }
    for (size_t index = 0; index < count; index++) {
        uint32_t command = I2C_READ;
        if (index == count - 1) {
            command |= I2C_NACK | I2C_STOP;
        }
        if (i2c_command(base, command) != 0) {
            goto failure;
        }
        if ((*i2c_register(base, I2C_STATUS) & I2C_RX_VALID) == 0) {
            goto failure;
        }
        destination[index] = (uint8_t)*i2c_register(base, I2C_RX_DATA);
    }
    return 0;

failure:
    *i2c_register(base, I2C_COMMAND) = I2C_ABORT;
    // ABORT preserves RX_VALID, and a READ publishes its byte before its STOP
    // can time out. Reading RX_DATA consumes any such byte.
    (void)*i2c_register(base, I2C_RX_DATA);
    return -1;
}
