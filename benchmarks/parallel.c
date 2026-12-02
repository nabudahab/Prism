// Fixed-work ROM/MSIP kernels for one to four harts. Hart 0 measures
// mcycle across release/completion barriers and verifies final results outside
// that interval. Consumers check ring payloads during the timed transfer.
// Ring pairs divide a fixed message count; the one-hart baseline enqueues and
// consumes locally.
// The system_tb case coherent_parallel runs it on one to four harts.
// Run: make sim configs/duo.toml BENCH=system_tb CASE=coherent_parallel
#include "../verification/programs/multihart.h"

_Static_assert(PRISM_HART_COUNT >= 1 && PRISM_HART_COUNT <= 4,
               "parallel.c requires one to four harts");

enum {
    SIDE = 16,
    ELEMENTS = 1024,
    RING_SLOTS = 16,
    MESSAGES = 256,
    HANDOFFS = 128,
    INCREMENTS = 1024
};
enum {
    MATRIX, SORT, RING, PING_PONG, FALSE_SHARING, PADDED, KERNELS
};

static const char *const names[KERNELS] = {
    "matrix_rows", "parallel_mergesort", "spsc_ring", "line_ping_pong",
    "packed_counters", "padded_counters"
};
static uint32_t left[SIDE][SIDE] __attribute__((aligned(16)));
static uint32_t right[SIDE][SIDE] __attribute__((aligned(16)));
static uint32_t output[SIDE][SIDE] __attribute__((aligned(16)));
static int32_t values[ELEMENTS] __attribute__((aligned(16)));
static int32_t scratch[ELEMENTS] __attribute__((aligned(16)));

typedef struct {
    mh_line_t head;
    mh_line_t tail;
    volatile uint32_t slot[RING_SLOTS];
} ring_t;
static ring_t rings[2] __attribute__((aligned(16)));
static mh_line_t token __attribute__((aligned(16)));
static volatile uint32_t packed[MH_MAX_HARTS] __attribute__((aligned(16)));
static mh_line_t padded[MH_MAX_HARTS] __attribute__((aligned(16)));
static mh_line_t errors[MH_MAX_HARTS] __attribute__((aligned(16)));
static mh_line_t checksums[MH_MAX_HARTS] __attribute__((aligned(16)));

static void merge(uint32_t begin, uint32_t middle, uint32_t end)
{
    uint32_t l = begin;
    uint32_t r = middle;
    uint32_t out = begin;
    while (l < middle && r < end) {
        if (values[l] <= values[r]) {
            scratch[out++] = values[l++];
        }
        else {
            scratch[out++] = values[r++];
        }
    }
    while (l < middle) {
        scratch[out++] = values[l++];
    }
    while (r < end) {
        scratch[out++] = values[r++];
    }
    for (uint32_t i = begin; i < end; i++) {
        values[i] = scratch[i];
    }
}

static void sort(uint32_t begin, uint32_t end)
{
    if (end - begin < 2) {
        return;
    }
    uint32_t middle = begin + (end - begin) / 2u;
    sort(begin, middle);
    sort(middle, end);
    merge(begin, middle, end);
}

static uint32_t payload(uint32_t sequence, uint32_t pair)
{
    return (sequence * 17u) ^ (0xa5a50000u + pair);
}

static void ring_kernel(uint32_t hart)
{
    uint32_t pairs = (PRISM_HART_COUNT + 1u) / 2u;
    uint32_t pair = hart / 2u;
    uint32_t count = MESSAGES / pairs;
    uint32_t checksum = 0;
    ring_t *queue = &rings[pair];
    if (2u * pair + 1u >= PRISM_HART_COUNT) {
        for (uint32_t sequence = 0; sequence < count; sequence++) {
            queue->slot[sequence % RING_SLOTS] = payload(sequence, pair);
            mh_fence();
            queue->head.value = sequence + 1;
            mh_fence();
            uint32_t value = queue->slot[sequence % RING_SLOTS];
            errors[hart].value |= value != payload(sequence, pair);
            checksum += value;
            mh_fence();
            queue->tail.value = sequence + 1;
        }
    }
    else if ((hart & 1u) == 0) {
        for (uint32_t sequence = 0; sequence < count; sequence++) {
            while (sequence - queue->tail.value >= RING_SLOTS) {
            }
            // Tail acknowledges consumption before the producer reuses a slot.
            mh_fence();
            queue->slot[sequence % RING_SLOTS] = payload(sequence, pair);
            mh_fence();
            queue->head.value = sequence + 1;
        }
    }
    else {
        for (uint32_t sequence = 0; sequence < count; sequence++) {
            while (queue->head.value <= sequence) {
            }
            mh_fence();
            uint32_t value = queue->slot[sequence % RING_SLOTS];
            errors[hart].value |= value != payload(sequence, pair);
            checksum += value;
            mh_fence();
            queue->tail.value = sequence + 1;
        }
    }
    checksums[hart].value = checksum;
}

static void kernel(uint32_t which, uint32_t hart)
{
    switch (which) {
        case MATRIX: {
            uint32_t begin = SIDE * hart / PRISM_HART_COUNT;
            uint32_t end = SIDE * (hart + 1u) / PRISM_HART_COUNT;
            for (uint32_t row = begin; row < end; row++) {
                for (uint32_t column = 0; column < SIDE; column++) {
                    uint32_t sum = 0;
                    for (uint32_t k = 0; k < SIDE; k++) {
                        sum += left[row][k] * right[k][column];
                    }
                    output[row][column] = sum;
                }
            }
            break;
        }

        case SORT: {
            sort(ELEMENTS * hart / PRISM_HART_COUNT,
                ELEMENTS * (hart + 1u) / PRISM_HART_COUNT);
            mh_barrier(hart);
            // Each merge stage has disjoint writers; all chunks finish first.
            for (uint32_t width = 1; width < PRISM_HART_COUNT; width *= 2u) {
                if (hart % (2u * width) == 0 && hart + width < PRISM_HART_COUNT) {
                    uint32_t end = hart + 2u * width;
                    if (end > PRISM_HART_COUNT) {
                        end = PRISM_HART_COUNT;
                    }
                    merge(ELEMENTS * hart / PRISM_HART_COUNT,
                        ELEMENTS * (hart + width) / PRISM_HART_COUNT,
                        ELEMENTS * end / PRISM_HART_COUNT);
                }
                mh_barrier(hart);
            }
            break;
        }

        case RING: {
            ring_kernel(hart);
            break;
        }

        case PING_PONG: {
            for (uint32_t i = 0; i < (HANDOFFS + PRISM_HART_COUNT - 1u - hart) / PRISM_HART_COUNT; i++) {
                while (token.value != hart) {
                }
                mh_fence();
                token.value = (hart + 1u) % PRISM_HART_COUNT;
                checksums[hart].value++;
            }
            break;
        }

        case FALSE_SHARING: {
            for (uint32_t i = 0; i < (INCREMENTS + PRISM_HART_COUNT - 1u - hart) / PRISM_HART_COUNT; i++) {
                packed[hart]++;
            }
            break;
        }

        case PADDED: {
            for (uint32_t i = 0; i < (INCREMENTS + PRISM_HART_COUNT - 1u - hart) / PRISM_HART_COUNT; i++) {
                padded[hart].value++;
            }
            break;
        }
    }
}

static void initialize(uint32_t which)
{
    for (uint32_t hart = 0; hart < PRISM_HART_COUNT; hart++) {
        errors[hart].value = 0;
        checksums[hart].value = 0;
        packed[hart] = 0;
        padded[hart].value = 0;
    }
    if (which == MATRIX) {
        for (uint32_t row = 0; row < SIDE; row++) {
            for (uint32_t column = 0; column < SIDE; column++) {
                left[row][column] = row + column + 1;
                right[row][column] = row + column + 1;
            }
        }
    }
    else if (which == SORT) {
        // Odd multiplication permutes the 10-bit indices into unique values.
        for (uint32_t i = 0; i < ELEMENTS; i++) {
            values[i] = (int32_t)((i * 73u + 19u) & (ELEMENTS - 1u)) - ELEMENTS / 2;
        }
    }
    else if (which == RING) {
        for (uint32_t pair = 0; pair < 2; pair++) {
            rings[pair].head.value = 0;
            rings[pair].tail.value = 0;
        }
    }
    else if (which == PING_PONG) {
        token.value = 0;
    }
}

static void check(uint32_t which)
{
    uint32_t failed = 0;
    uint32_t checksum = 0;
    if (which == MATRIX) {
        // Closed-form oracle from matrix_multiply.c, independent of kernel loops.
        for (uint32_t row = 0; row < SIDE; row++) {
            for (uint32_t column = 0; column < SIDE; column++) {
                uint32_t expected = 1496u + 136u * row + 136u * column + 16u * row * column;
                failed |= output[row][column] != expected;
                checksum += output[row][column];
            }
        }
    }
    else if (which == SORT) {
        for (uint32_t i = 0; i < ELEMENTS; i++) {
            failed |= values[i] != (int32_t)i - ELEMENTS / 2;
            checksum += (uint32_t)values[i];
        }
    }
    else if (which == RING) {
        uint32_t pairs = (PRISM_HART_COUNT + 1u) / 2u;
        uint32_t expected = 0;
        for (uint32_t pair = 0; pair < pairs; pair++) {
            failed |= rings[pair].head.value != MESSAGES / pairs;
            failed |= rings[pair].tail.value != MESSAGES / pairs;
            for (uint32_t i = 0; i < MESSAGES / pairs; i++) {
                expected += payload(i, pair);
            }
        }
        for (uint32_t hart = 0; hart < PRISM_HART_COUNT; hart++) {
            failed |= errors[hart].value;
            checksum += checksums[hart].value;
        }
        failed |= checksum != expected;
    }
    else if (which == PING_PONG) {
        failed |= token.value != HANDOFFS % PRISM_HART_COUNT;
        for (uint32_t hart = 0; hart < PRISM_HART_COUNT; hart++) {
            failed |= checksums[hart].value != (HANDOFFS + PRISM_HART_COUNT - 1u - hart) / PRISM_HART_COUNT;
            checksum += checksums[hart].value;
        }
        failed |= checksum != HANDOFFS;
    }
    else {
        for (uint32_t hart = 0; hart < PRISM_HART_COUNT; hart++) {
            uint32_t value = which == FALSE_SHARING ? packed[hart] : padded[hart].value;
            failed |= value != (INCREMENTS + PRISM_HART_COUNT - 1u - hart) / PRISM_HART_COUNT;
            checksum += value;
        }
        failed |= checksum != INCREMENTS;
    }
    MH_REPORT->row[which].checksum = checksum;
    MH_REPORT->row[which].forbidden = failed;
    if (failed) {
        MH_REPORT->status = MH_BAD;
    }
}

static void run(uint32_t hart)
{
    for (uint32_t which = 0; which < KERNELS; which++) {
        uint32_t start = 0;
        if (hart == 0) {
            initialize(which);
        }
        mh_barrier(hart);
        if (hart == 0) {
            start = cycles();
        }
        mh_barrier(hart);
        kernel(which, hart);
        mh_barrier(hart);
        if (hart == 0) {
            MH_REPORT->row[which].cycles = cycles() - start;
            MH_REPORT->row[which].samples = 1;
            check(which);
        }
        mh_barrier(hart);
    }
    if (hart == 0 && MH_REPORT->status != MH_BAD) {
        MH_REPORT->status = MH_OK;
    }
}

int main(void)
{
    mh_report_init(2, KERNELS);
    for (uint32_t which = 0; which < KERNELS; which++) {
        mh_name(which, names[which]);
        MH_REPORT->row[which].participants = PRISM_HART_COUNT;
    }
    mh_start(run);
    return 0;
}
