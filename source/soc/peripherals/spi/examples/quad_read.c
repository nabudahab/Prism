#include <stdint.h>
#include "prism_memory_map.h"
#include "riscv.h"

// The application owns SPI and uses the flash profile of spi_tb's segments case: quad mode is
// enabled at the device, addresses have 24 bits, and 0x6b/0xeb need eight/six
// released dummy clocks. Match these phases to the attached device's protocol.
enum {
    SINGLE = 0,
    QUAD = PRISM_SPI_SEGMENT_CONFIG_QUAD_MASK,
    TRANSMIT = 0,
    RECEIVE = 1 << PRISM_SPI_SEGMENT_CONFIG_DIRECTION_SHIFT,
    DUMMY = 2 << PRISM_SPI_SEGMENT_CONFIG_DIRECTION_SHIFT,
    READ_114 = 0x6b,
    READ_144 = 0xeb
};

volatile uint32_t qspi_example_words[4]; // debugger-visible receive results

static uint32_t segment(uint32_t config, uint32_t clocks, uint32_t payload)
{
    while (PRISM_SPI->segment_status & PRISM_SPI_SEGMENT_STATUS_BUSY_MASK) {
    }
    PRISM_SPI->segment_config = config;
    PRISM_SPI->segment_length = clocks;
    PRISM_SPI->segment_tx = payload;
    fence();
    PRISM_SPI->segment_command = PRISM_SPI_SEGMENT_COMMAND_START_MASK;
    fence();
    while (!(PRISM_SPI->segment_status & PRISM_SPI_SEGMENT_STATUS_COMPLETE_MASK)) {
    }
    uint32_t result = PRISM_SPI->segment_rx;
    fence();
    return result;
}

static void read_words(uint32_t opcode, uint32_t address, unsigned first_word)
{
    while (PRISM_SPI->segment_status & PRISM_SPI_SEGMENT_STATUS_BUSY_MASK) {
    }
    PRISM_SPI->cs_hold = PRISM_SPI_CS_HOLD_ENABLE_MASK;
    fence();
    segment(SINGLE | TRANSMIT, 8, opcode); // one command byte
    if (opcode == READ_114) {
        segment(SINGLE | TRANSMIT, 24, address); // three address bytes
        segment(QUAD | DUMMY, 8, 0);
    }
    else {
        segment(QUAD | TRANSMIT, 6, address); // six address nibbles
        segment(QUAD | DUMMY, 6, 0);
    }
    qspi_example_words[first_word] = segment(QUAD | RECEIVE, 8, 0);
    qspi_example_words[first_word + 1] = segment(QUAD | RECEIVE, 8, 0);
    PRISM_SPI->cs_hold = 0;
    fence();
}

int main(void)
{
    uint32_t required = PRISM_SPI_CAPABILITIES_QSPI_SEGMENTS_MASK |
        PRISM_SPI_CAPABILITIES_WIDTH1_MASK | PRISM_SPI_CAPABILITIES_WIDTH4_MASK |
        PRISM_SPI_CAPABILITIES_DUMMY_MASK;
    if ((PRISM_SPI->capabilities & required) != required) {
        return 1;
    }
    PRISM_SPI->irq_enable = 0;
    PRISM_SPI->divider = 5; // 100 MHz / (2 * 5) = 10 MHz SCK
    read_words(READ_114, 0x123456, 0);
    read_words(READ_144, 0x123456, 2);
    for (;;) {
    }
}
