// ROM/MSIP DMA workload on one or two coherent harts with UART TX/RX bound.
// Hart 0 starts every transfer; hart 1 dirties and checks buffers on command.
// Fences order commands and acknowledgment reads. The helper drains queued
// payload stores through a blocking IRQ PRESENT read before acknowledging;
// this preserves dirty resident buffers for the DMA snoops. Hart 0 writes its
// own buffers after handover fences and starts DMA through uncached registers.
// Rows: own_dirty_copy, peer_dirty_copy, partial_line, two_channels,
// uart_paced (TX/RX requests and ordered loopback bytes), interrupt_completion
// (the DMA interrupt callback clears DONE), errors. Peer rows need hart 1;
// the other rows also run on one hart. system_tb decodes every transmitted byte.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=dma_workload_ram1_async0
#include "multihart.h"
#include "soc_bench_bindings.h"
#include "prism_irq_handlers.h"

#ifndef BENCH_DMA_BASE
#define BENCH_DMA_BASE PRISM_DMA_BASE
#endif
#ifndef BENCH_DMA_IRQ_MASK
#define BENCH_DMA_IRQ_MASK PRISM_IRQ_DMA_MASK
#endif
#ifndef BENCH_DMA_IRQ_HANDLER
#define BENCH_DMA_IRQ_HANDLER dma_irq_handler
#endif
#ifndef BENCH_UART_TX_REQUEST
#define BENCH_UART_TX_REQUEST PRISM_DMA_REQUEST_UART_TX
#endif
#ifndef BENCH_UART_RX_REQUEST
#define BENCH_UART_RX_REQUEST PRISM_DMA_REQUEST_UART_RX
#endif
#define BENCH_DMA ((prism_dma_regs_t *)(uintptr_t)BENCH_DMA_BASE)

enum {
    WORDS = 64,
    TEXT_BYTES = 8,
    UART_DIVIDER = 64, // 64 peripheral edges per bit; 640 per 8N1 frame.
    IRQ_TIMEOUT = 200000, // CPU cycles allowed for DMA completion and ROM dispatch.
    ROWS = 7
};
enum {
    COMMAND_DIRTY = 1, // Hart 1 fills source with its pattern and destination with junk.
    COMMAND_CHECK,     // Hart 1 compares destination with its pattern.
    COMMAND_LINE,      // Hart 1 fills line with its marker bytes.
    COMMAND_EXIT
};

#define CONTROL(size, request) (PRISM_DMA_CHANNEL0_CONTROL_ENABLE_MASK | \
    ((uint32_t)(size) << PRISM_DMA_CHANNEL0_CONTROL_SIZE_SHIFT) | \
    ((uint32_t)(request) << PRISM_DMA_CHANNEL0_CONTROL_REQUEST_SHIFT))
#define BOTH_INCREMENT (PRISM_DMA_CHANNEL0_CONTROL_SOURCE_INCREMENT_MASK | \
    PRISM_DMA_CHANNEL0_CONTROL_DESTINATION_INCREMENT_MASK)
#define STATUS_BUSY PRISM_DMA_CHANNEL0_STATUS_BUSY_MASK
#define STATUS_DONE PRISM_DMA_CHANNEL0_STATUS_DONE_MASK
#define STATUS_READ_ERROR PRISM_DMA_CHANNEL0_STATUS_READ_ERROR_MASK
#define STATUS_WRITE_ERROR PRISM_DMA_CHANNEL0_STATUS_WRITE_ERROR_MASK
#define STATUS_CONFIGURATION_ERROR PRISM_DMA_CHANNEL0_STATUS_CONFIGURATION_ERROR_MASK

static const char *const names[ROWS] = {
    "own_dirty_copy", "peer_dirty_copy", "partial_line", "two_channels", "uart_paced",
    "interrupt_completion", "errors"
};
static volatile uint32_t source[WORDS] __attribute__((aligned(16)));
static volatile uint32_t destination[WORDS] __attribute__((aligned(16)));
static volatile uint32_t second_source[WORDS] __attribute__((aligned(16)));
static volatile uint32_t second_destination[WORDS] __attribute__((aligned(16)));
static volatile uint8_t line[16] __attribute__((aligned(16)));
static volatile uint8_t patch[4] __attribute__((aligned(16)));
static volatile uint8_t text[TEXT_BYTES] __attribute__((aligned(16)));
static volatile uint8_t received[TEXT_BYTES] __attribute__((aligned(16)));
static volatile uint32_t interrupt_count;
static volatile uint32_t interrupt_status;
static volatile uint32_t interrupt_errors;
static mh_line_t command __attribute__((aligned(16)));
static mh_line_t acknowledged __attribute__((aligned(16)));
static mh_line_t peer_errors __attribute__((aligned(16)));

// Registers of one channel; the two blocks are 0x20 bytes apart.
typedef struct {
    volatile uint32_t source;
    volatile uint32_t destination;
    volatile uint32_t count;
    volatile uint32_t control;
    volatile uint32_t status;
} channel_t;

static channel_t *channel(uint32_t index)
{
    return (channel_t *)((uintptr_t)BENCH_DMA_BASE + PRISM_DMA_CHANNEL1_SOURCE_OFFSET * index);
}

static uint32_t pattern(uint32_t seed, uint32_t index)
{
    return (seed * 0x9e3779b1u) ^ (index * 0x01000193u) ^ 0x5a5a0000u;
}

static void start(uint32_t index, uintptr_t from, uintptr_t to, uint32_t count, uint32_t control)
{
    channel_t *regs = channel(index);
    regs->source = (uint32_t)from;
    regs->destination = (uint32_t)to;
    regs->count = count;
    regs->control = control;
}

static uint32_t finish(uint32_t index)
{
    channel_t *regs = channel(index);
    while (regs->status & STATUS_BUSY) {
    }
    return regs->status;
}

// Hart 1 acts on each new command value and then echoes it.
static void order(uint32_t value)
{
    if (PRISM_HART_COUNT > 1) {
        mh_fence();
        command.value = value;
        while (acknowledged.value != value) {
        }
        mh_fence();
    }
}

static void helper(void)
{
    uint32_t handled = 0;
    for (;;) {
        uint32_t value = command.value;
        if (value == handled) {
            continue;
        }
        mh_fence();
        if ((value & 0xffu) == COMMAND_DIRTY) {
            for (uint32_t i = 0; i < WORDS; i++) {
                source[i] = pattern(value, i);
                destination[i] = 0xdead0000u | i;
            }
        }
        else if ((value & 0xffu) == COMMAND_CHECK) {
            uint32_t wrong = 0;
            for (uint32_t i = 0; i < WORDS; i++) {
                wrong += destination[i] != pattern(value - 1u, i);
            }
            peer_errors.value = wrong;
        }
        else if ((value & 0xffu) == COMMAND_LINE) {
            for (uint32_t i = 0; i < sizeof line; i++) {
                line[i] = (uint8_t)(0xa0u + i);
            }
        }
        handled = value;
        // A completed uncached read drains the private queue without cleaning
        // resident buffers (dcache_if.vh); the acknowledgment follows that edge.
        (void)BENCH_IRQ_REGS->present;
        acknowledged.value = value;
        if ((value & 0xffu) == COMMAND_EXIT) {
            return;
        }
    }
}

static uint32_t own_dirty_copy(void)
{
    uint32_t errors = 0;
    for (uint32_t i = 0; i < WORDS; i++) {
        source[i] = pattern(7, i);
        destination[i] = 0xbad00000u | i;
    }
    start(0, (uintptr_t)source, (uintptr_t)destination, WORDS, CONTROL(2, 0) | BOTH_INCREMENT);
    errors += finish(0) != STATUS_DONE;
    for (uint32_t i = 0; i < WORDS; i++) {
        errors += destination[i] != pattern(7, i);
    }
    errors += channel(0)->count != 0;
    errors += channel(0)->source != (uint32_t)(uintptr_t)source + 4u * WORDS;
    errors += channel(0)->destination != (uint32_t)(uintptr_t)destination + 4u * WORDS;
    return errors;
}

static uint32_t peer_dirty_copy(void)
{
    uint32_t errors = 0;
    uint32_t dirty = 0x100u | COMMAND_DIRTY;
    order(dirty);
    // Eight-byte units: half as many as words.
    start(0, (uintptr_t)source, (uintptr_t)destination, WORDS / 2u, CONTROL(3, 0) | BOTH_INCREMENT);
    errors += finish(0) != STATUS_DONE;
    for (uint32_t i = 0; i < WORDS; i++) {
        errors += destination[i] != pattern(dirty, i);
    }
    order(dirty + 1u); // COMMAND_CHECK against the same pattern.
    errors += peer_errors.value;
    return errors;
}

static uint32_t partial_line(void)
{
    uint32_t errors = 0;
    order(0x200u | COMMAND_LINE);
    for (uint32_t i = 0; i < sizeof patch; i++) {
        patch[i] = (uint8_t)(0x11u * (i + 1u));
    }
    start(0, (uintptr_t)patch, (uintptr_t)line + 5u, sizeof patch, CONTROL(0, 0) | BOTH_INCREMENT);
    errors += finish(0) != STATUS_DONE;
    for (uint32_t i = 0; i < sizeof line; i++) {
        uint8_t expected = i >= 5u && i < 9u ? (uint8_t)(0x11u * (i - 4u)) : (uint8_t)(0xa0u + i);
        errors += line[i] != expected;
    }
    return errors;
}

static uint32_t two_channels(void)
{
    uint32_t errors = 0;
    for (uint32_t i = 0; i < WORDS; i++) {
        source[i] = pattern(21, i);
        second_source[i] = pattern(22, i);
        destination[i] = 0;
        second_destination[i] = 0;
    }
    start(0, (uintptr_t)source, (uintptr_t)destination, WORDS, CONTROL(2, 0) | BOTH_INCREMENT);
    start(1, (uintptr_t)second_source, (uintptr_t)second_destination, 4u * WORDS, CONTROL(0, 0) | BOTH_INCREMENT);
    errors += finish(0) != STATUS_DONE;
    errors += finish(1) != STATUS_DONE;
    for (uint32_t i = 0; i < WORDS; i++) {
        errors += destination[i] != pattern(21, i);
        errors += second_destination[i] != pattern(22, i);
    }
    return errors;
}

// Channel 1 consumes each looped-back byte only when RX_VALID raises rx_request.
static uint32_t uart_paced(void)
{
    uint32_t errors = 0;
    uint32_t begin;
    for (uint32_t i = 0; i < TEXT_BYTES; i++) {
        text[i] = (uint8_t)('a' + i);
        received[i] = 0;
    }
    BENCH_UART_REGS->divider = UART_DIVIDER;
    start(1, (uintptr_t)&BENCH_UART_REGS->rx, (uintptr_t)received, TEXT_BYTES,
        CONTROL(0, BENCH_UART_RX_REQUEST) | PRISM_DMA_CHANNEL0_CONTROL_DESTINATION_INCREMENT_MASK);
    begin = cycles();
    start(0, (uintptr_t)text, (uintptr_t)&BENCH_UART_REGS->tx, TEXT_BYTES,
        CONTROL(0, BENCH_UART_TX_REQUEST) | PRISM_DMA_CHANNEL0_CONTROL_SOURCE_INCREMENT_MASK);
    errors += finish(0) != STATUS_DONE;
    errors += cycles() - begin < (TEXT_BYTES - 1u) * 10u * UART_DIVIDER;
    errors += finish(1) != STATUS_DONE;
    while (!(BENCH_UART_REGS->status & PRISM_UART_STATUS_TX_READY_MASK)) {
    }
    errors += channel(0)->destination != (uint32_t)(uintptr_t)&BENCH_UART_REGS->tx;
    errors += channel(1)->source != (uint32_t)(uintptr_t)&BENCH_UART_REGS->rx;
    errors += channel(1)->destination != (uint32_t)(uintptr_t)received + TEXT_BYTES;
    errors += channel(0)->count != 0 || channel(1)->count != 0;
    errors += BENCH_UART_REGS->status != PRISM_UART_STATUS_TX_READY_MASK;
    for (uint32_t i = 0; i < TEXT_BYTES; i++) {
        errors += received[i] != (uint8_t)('a' + i);
    }
    return errors;
}

void BENCH_DMA_IRQ_HANDLER(void)
{
    interrupt_status = channel(0)->status;
    interrupt_errors += BENCH_DMA->irq_pending != 1u;
    interrupt_errors += csr_read(mcause) != (INTERRUPT_BIT | IRQ_EXTERNAL);
    interrupt_errors += csr_read(mhartid) != 0;
    channel(0)->status = STATUS_DONE;
    interrupt_errors += BENCH_DMA->irq_pending != 0;
    interrupt_count++;
}

static uint32_t interrupt_completion(void)
{
    uint32_t errors = 0;
    uint32_t begin;
    channel(0)->status = STATUS_DONE;
    channel(1)->status = STATUS_DONE;
    interrupt_count = 0;
    interrupt_errors = 0;
    BENCH_DMA->irq_enable = 1u;
    BENCH_IRQ_REGS->enable = BENCH_DMA_IRQ_MASK;
    csr_write(mie, UINT32_C(1) << IRQ_EXTERNAL);
    csr_set(mstatus, 8u); // mstatus.MIE enables trap delivery on hart 0.
    for (uint32_t i = 0; i < WORDS; i++) {
        source[i] = pattern(31, i);
        destination[i] = 0;
    }
    start(0, (uintptr_t)source, (uintptr_t)destination, WORDS, CONTROL(2, 0) | BOTH_INCREMENT);
    begin = cycles();
    while (interrupt_count == 0 && cycles() - begin < IRQ_TIMEOUT) {
    }
    csr_clear(mstatus, 8u);
    csr_write(mie, 0);
    errors += interrupt_count != 1u;
    errors += interrupt_status != STATUS_DONE;
    errors += interrupt_errors;
    errors += channel(0)->status != 0;
    errors += channel(0)->count != 0;
    errors += BENCH_DMA->irq_pending != 0;
    errors += BENCH_IRQ_REGS->pending != 0 || BENCH_IRQ_REGS->active != 0;
    BENCH_DMA->irq_enable = 0;
    BENCH_IRQ_REGS->enable = 0;
    for (uint32_t i = 0; i < WORDS; i++) {
        errors += destination[i] != pattern(31, i);
    }
    return errors;
}

static uint32_t errors_row(void)
{
    uint32_t errors = 0;
    channel_t *regs = channel(1);
    BENCH_DMA->irq_enable = 0;
    channel(0)->status = STATUS_DONE; // Leave only channel 1's flags pending.

    // A word unit at an odd address and an unconnected request are refused.
    start(1, (uintptr_t)source + 1u, (uintptr_t)destination, 4, CONTROL(2, 0));
    errors += regs->status != STATUS_CONFIGURATION_ERROR;
    errors += (regs->control & PRISM_DMA_CHANNEL0_CONTROL_ENABLE_MASK) != 0;
    start(1, (uintptr_t)source, (uintptr_t)destination, 4, CONTROL(2, 31));
    errors += regs->status != STATUS_CONFIGURATION_ERROR;
    errors += BENCH_DMA->irq_pending != 2u;

    // Nothing to move completes at once.
    start(1, (uintptr_t)source, (uintptr_t)destination, 0, CONTROL(2, 0));
    errors += regs->status != STATUS_DONE;

    // An unmapped source and the read-only boot ROM as destination.
    start(1, (uintptr_t)PRISM_MMIO_BASE - 16u, (uintptr_t)destination, 4, CONTROL(2, 0));
    errors += finish(1) != STATUS_READ_ERROR;
    errors += regs->count != 4;
    start(1, (uintptr_t)source, (uintptr_t)PRISM_BOOT_ROM_BASE, 4, CONTROL(2, 0));
    errors += finish(1) != STATUS_WRITE_ERROR;
    errors += regs->count != 4;

    regs->status = STATUS_WRITE_ERROR;
    errors += regs->status != 0;
    errors += BENCH_DMA->irq_pending != 0;
    return errors;
}

static void run(uint32_t hart)
{
    static uint32_t (*const rows[ROWS])(void) = {
        own_dirty_copy, peer_dirty_copy, partial_line, two_channels, uart_paced,
        interrupt_completion, errors_row
    };
    if (hart == 1) {
        helper();
    }
    if (hart != 0) {
        return;
    }
    for (uint32_t row = 0; row < ROWS; row++) {
        if (MH_REPORT->row[row].participants > PRISM_HART_COUNT) {
            continue;
        }
        uint32_t begin = cycles();
        uint32_t errors = rows[row]();
        MH_REPORT->row[row].cycles = cycles() - begin;
        MH_REPORT->row[row].samples = 1;
        MH_REPORT->row[row].forbidden = errors;
        if (errors) {
            MH_REPORT->status = MH_BAD;
        }
    }
    order(0x300u | COMMAND_EXIT);
    if (MH_REPORT->status != MH_BAD) {
        MH_REPORT->status = MH_OK;
    }
}

int main(void)
{
    mh_report_init(2, ROWS);
    for (uint32_t row = 0; row < ROWS; row++) {
        mh_name(row, names[row]);
        // peer_dirty_copy and partial_line require hart 1.
        MH_REPORT->row[row].participants = row == 1 || row == 2 ? 2 : 1;
    }
    mh_start(run);
    return 0;
}
