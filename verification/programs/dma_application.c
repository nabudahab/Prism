#include <stdint.h>
#include "prism_memory_map.h"
#include "soc_bench_bindings.h"

// ROM-loaded RAM application for system_tb's dma_application case. The boot
// hart's data cache holds the buffers while the fabric snoops it for DMA beats.
// Rows: dirty_source (DMA copies source lines the CPU holds dirty over
// destination lines it has cached and checked), partial_line (byte units into
// a line the CPU holds dirty) and repeat_pass (a REPEAT channel reloads its
// start values until stopped). The verdict reaches UART TX through DMA paced
// by the UART TX request, so the expected text also checks request pacing.
// Run: make sim verification/configs/base_dma.toml BENCH=system_tb CASE=dma_application

enum {
    WORDS = 16,
    PASS_UNITS = 4
};

static volatile uint32_t source[WORDS] __attribute__((aligned(16)));
static volatile uint32_t destination[WORDS] __attribute__((aligned(16)));
static volatile uint8_t line[16] __attribute__((aligned(16)));
static const char success[] = "DMA PASS\n";
static const char failure[] = "DMA FAIL\n";

#define BOTH_INCREMENT (PRISM_DMA_CHANNEL0_CONTROL_SOURCE_INCREMENT_MASK | \
    PRISM_DMA_CHANNEL0_CONTROL_DESTINATION_INCREMENT_MASK)

// Wait for channel 0 to stop, clear its flags and return the final STATUS.
static uint32_t finish_channel0(void)
{
    uint32_t status;
    do {
        status = BENCH_DMA_REGS->channel0_status;
    } while (status & PRISM_DMA_CHANNEL0_STATUS_BUSY_MASK);
    BENCH_DMA_REGS->channel0_status = status;
    return status;
}

// The program uses no FENCE: a FENCE that cleans the data cache would leave
// no MODIFIED line for the snoops to find.
static void start_channel0(const volatile void *from, volatile void *to, uint32_t units, uint32_t control)
{
    BENCH_DMA_REGS->channel0_source = (uint32_t)(uintptr_t)from;
    BENCH_DMA_REGS->channel0_destination = (uint32_t)(uintptr_t)to;
    BENCH_DMA_REGS->channel0_count = units;
    BENCH_DMA_REGS->channel0_control = PRISM_DMA_CHANNEL0_CONTROL_ENABLE_MASK | control;
}

// The CPU reads the copy through its own cached destination lines, so the
// result is right only if the DMA reads take the dirty source data and the DMA
// writes replace the cached destination data.
static uint32_t dirty_source(void)
{
    uint32_t errors = 0;
    for (uint32_t i = 0; i < WORDS; i++) {
        destination[i] = 0;
    }
    for (uint32_t i = 0; i < WORDS; i++) {
        errors += destination[i] != 0;
        source[i] = 0x5a000000u + i;
    }
    start_channel0(source, destination, WORDS, (2u << PRISM_DMA_CHANNEL0_CONTROL_SIZE_SHIFT) | BOTH_INCREMENT);
    errors += finish_channel0() != PRISM_DMA_CHANNEL0_STATUS_DONE_MASK;
    for (uint32_t i = 0; i < WORDS; i++) {
        errors += destination[i] != 0x5a000000u + i;
    }
    return errors;
}

// DMA writes bytes 4 to 7 of a line the CPU has dirtied; the other bytes keep
// the CPU's values.
static uint32_t partial_line(void)
{
    uint32_t errors = 0;
    for (uint32_t i = 0; i < 16u; i++) {
        line[i] = (uint8_t)(0x30u + i);
    }
    source[0] = 0xa3a2a1a0u;
    start_channel0(source, &line[4], 4, BOTH_INCREMENT);
    errors += finish_channel0() != PRISM_DMA_CHANNEL0_STATUS_DONE_MASK;
    for (uint32_t i = 0; i < 16u; i++) {
        uint8_t expected = i >= 4u && i < 8u ? (uint8_t)(0xa0u + i - 4u) : (uint8_t)(0x30u + i);
        errors += line[i] != expected;
    }
    return errors;
}

// An unpaced REPEAT channel rewrites the same four destination words until
// software stops it. The stopped registers name a unit of the current pass.
static uint32_t repeat_pass(void)
{
    uint32_t errors = 0;
    uint32_t moved;
    for (uint32_t i = 0; i < WORDS; i++) {
        source[i] = 0xc0000000u + i;
        destination[i] = 0;
    }
    start_channel0(source, destination, PASS_UNITS, (2u << PRISM_DMA_CHANNEL0_CONTROL_SIZE_SHIFT) |
        BOTH_INCREMENT | PRISM_DMA_CHANNEL0_CONTROL_REPEAT_MASK);
    while (!(BENCH_DMA_REGS->channel0_status & PRISM_DMA_CHANNEL0_STATUS_DONE_MASK)) {
    }
    errors += !(BENCH_DMA_REGS->channel0_status & PRISM_DMA_CHANNEL0_STATUS_BUSY_MASK);
    BENCH_DMA_REGS->channel0_control = 0;
    errors += finish_channel0() != PRISM_DMA_CHANNEL0_STATUS_DONE_MASK;
    moved = PASS_UNITS - BENCH_DMA_REGS->channel0_count;
    errors += moved >= PASS_UNITS;
    errors += BENCH_DMA_REGS->channel0_source != (uint32_t)(uintptr_t)&source[moved];
    errors += BENCH_DMA_REGS->channel0_destination != (uint32_t)(uintptr_t)&destination[moved];
    for (uint32_t i = 0; i < WORDS; i++) {
        errors += destination[i] != (i < PASS_UNITS ? 0xc0000000u + i : 0u);
    }
    return errors;
}

int main(void)
{
    uint32_t errors = 0;
    const char *message;

    BENCH_DMA_REGS->irq_enable = 0;
    errors += dirty_source();
    errors += partial_line();
    errors += repeat_pass();

    message = errors ? failure : success;
    start_channel0(message, &BENCH_UART_REGS->tx, sizeof success - 1u,
        PRISM_DMA_CHANNEL0_CONTROL_SOURCE_INCREMENT_MASK |
        ((uint32_t)BENCH_UART_TX_REQUEST << PRISM_DMA_CHANNEL0_CONTROL_REQUEST_SHIFT));
    finish_channel0();
    for (;;) {
    }
}
