// Two ROM/MSIP harts exchange a sixteen-byte line in both directions. Run with
// two uncached tiles or one probed_data cache and one uncached tile. A blocking
// IRQ PRESENT read drains queued stores without cleaning resident data; the
// following flag tells the consumer the line is ready. The consumer reads it or
// patches byte/halfword lanes before reading. Both harts check preserved bytes.
// Fences run only between trials, so a cached producer's line stays dirty across each handoff.
// Run: make sim configs/duo.toml BENCH=system_tb CASE=coherent_handoff
#include "multihart.h"
#include "soc_bench_bindings.h"

enum {
    ITERATIONS = 32,
    READ_LINE = 0,
    PATCH_LINE = 1,
    ROWS = 2,
    LINE_BYTES = 16,
    PATCH_BYTE_OFFSET = 5, // Upper word of the low beat.
    PATCH_HALF_OFFSET = 10, // Lower word of the high beat.
    PATCH_BYTE = 0xab,
    PATCH_HALF = 0x1234
};

_Static_assert(PRISM_HART_COUNT == 2, "coherent_uncached.c requires two harts");

static volatile uint32_t payload[LINE_BYTES / sizeof(uint32_t)] __attribute__((aligned(16)));
static mh_line_t ready __attribute__((aligned(16)));
static mh_line_t done __attribute__((aligned(16)));
static mh_line_t errors[MH_MAX_HARTS] __attribute__((aligned(16)));

static uint32_t pattern(uint32_t sequence, uint32_t word)
{
    // Distinct byte lanes expose misplaced masks and stale halves of a line.
    return 0x70503010u ^ (sequence << 16) ^ (word * 0x01010101u);
}

static uint32_t check_line(uint32_t sequence, uint32_t operation)
{
    volatile uint8_t *bytes = (volatile uint8_t *)payload;
    uint32_t wrong = 0;
    for (uint32_t offset = 0; offset < LINE_BYTES; offset++) {
        uint8_t expected = (uint8_t)(pattern(sequence, offset / 4u) >> (8u * (offset % 4u)));
        if (operation == PATCH_LINE && offset == PATCH_BYTE_OFFSET) {
            expected = PATCH_BYTE;
        }
        if (operation == PATCH_LINE && offset == PATCH_HALF_OFFSET) {
            expected = PATCH_HALF & 0xffu;
        }
        if (operation == PATCH_LINE && offset == PATCH_HALF_OFFSET + 1u) {
            expected = PATCH_HALF >> 8;
        }
        wrong += bytes[offset] != expected;
    }
    return wrong;
}

static void run(uint32_t hart)
{
    for (uint32_t operation = 0; operation < ROWS; operation++) {
        errors[hart].value = 0;
        mh_barrier(hart);
        uint32_t begin = cycles();
        for (uint32_t producer = 0; producer < PRISM_HART_COUNT; producer++) {
            for (uint32_t iteration = 1; iteration <= ITERATIONS; iteration++) {
                uint32_t sequence = 1u + operation * 2u * ITERATIONS + producer * ITERATIONS + iteration;
                mh_barrier(hart);
                if (hart == producer) {
                    for (uint32_t word = 0; word < LINE_BYTES / sizeof(uint32_t); word++) {
                        payload[word] = pattern(sequence, word);
                    }
                    (void)BENCH_IRQ_REGS->present;
                    ready.value = sequence;
                    while (done.value != sequence) {
                    }
                    (void)BENCH_IRQ_REGS->present;
                    errors[hart].value += check_line(sequence, operation);
                }
                else {
                    while (ready.value != sequence) {
                    }
                    (void)BENCH_IRQ_REGS->present;
                    if (operation == PATCH_LINE) {
                        // Patch before reading either beat so preserved bytes can
                        // come from memory or a dirty peer line.
                        ((volatile uint8_t *)payload)[PATCH_BYTE_OFFSET] = PATCH_BYTE;
                        ((volatile uint16_t *)payload)[PATCH_HALF_OFFSET / sizeof(uint16_t)] = PATCH_HALF;
                    }
                    errors[hart].value += check_line(sequence, operation);
                    (void)BENCH_IRQ_REGS->present;
                    done.value = sequence;
                }
            }
        }
        mh_barrier(hart);
        if (hart == 0) {
            uint32_t wrong = errors[0].value + errors[1].value;
            MH_REPORT->row[operation].cycles = cycles() - begin;
            MH_REPORT->row[operation].forbidden = wrong;
            MH_REPORT->row[operation].samples = 1;
            MH_REPORT->row[operation].checksum = ITERATIONS * 2u;
            if (wrong) {
                MH_REPORT->status = MH_BAD;
            }
        }
        mh_barrier(hart);
    }
    if (hart == 0 && MH_REPORT->status != MH_BAD) {
        MH_REPORT->status = MH_OK;
    }
}

int main(void)
{
    mh_report_init(2, ROWS);
    mh_name(READ_LINE, "uncached_read_line");
    mh_name(PATCH_LINE, "uncached_patch_line");
    MH_REPORT->row[READ_LINE].participants = 2;
    MH_REPORT->row[PATCH_LINE].participants = 2;
    mh_start(run);
    return 0;
}
