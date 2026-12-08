// multihart.h workload for the A extension on 1..4 coherent harts.
// Every hart contends for the same shared lines: AMOADD and LR/SC counters,
// an AMOSWAP spinlock that guards a plain load/add/store counter, AMOMIN,
// AMOMAX and AMOOR on hart-specific values, and one line holding both an AMO
// counter and an LR/SC counter. Hart 0 checks every final value after a
// barrier and reports MH_OK only when all match. With two or more harts,
// two phases race plain stores
// against atomics on one word: hart 1 stores a tag in bits 31:16, fences and
// reads the word back, while hart 0 increments its low bits with AMOADD, then
// with LR/SC. A read whose tag differs from the stored one means an atomic
// overwrote the store. A separate rendezvous puts a completed peer store
// between one LR and one SC and checks the SC result and final word.
// Requires a core ISA with a.
// Run: make sim configs/duo.toml BENCH=system_tb CASE=coherent_atomics
// Run against Spike from RAM: make sim configs/duo.toml CASE=multihart_atomics
#include <stdint.h>
#include "multihart.h"

#define ITERATIONS 64u
#define ROWS 9u
#define RACE_ROW 6u

// Each counter sits in its own 16-byte line, except the two in shared_line.
static mh_line_t amo_counter __attribute__((aligned(16)));
static mh_line_t lrsc_counter __attribute__((aligned(16)));
static mh_line_t lock_word __attribute__((aligned(16)));
static mh_line_t locked_counter __attribute__((aligned(16)));
static mh_line_t minimum __attribute__((aligned(16)));
static mh_line_t maximum __attribute__((aligned(16)));
static mh_line_t bits __attribute__((aligned(16)));
static volatile uint32_t shared_line[4] __attribute__((aligned(16)));
static mh_line_t raced __attribute__((aligned(16)));
static mh_line_t race_done __attribute__((aligned(16)));
static mh_line_t race_errors[2] __attribute__((aligned(16)));

static const char *const names[ROWS] = {
    "amoadd", "lr_sc", "amoswap_lock", "amomin_amomax", "amoor", "same_line",
    "amoadd_vs_store", "lr_sc_vs_store", "sc_after_peer_store"
};

static inline uint32_t amoadd(volatile uint32_t *word, uint32_t value)
{
    uint32_t old;
    __asm__ volatile ("amoadd.w %0, %2, (%1)" : "=r"(old) : "r"(word), "r"(value) : "memory");
    return old;
}

static inline uint32_t amoswap_acquire(volatile uint32_t *word, uint32_t value)
{
    uint32_t old;
    __asm__ volatile ("amoswap.w.aq %0, %2, (%1)" : "=r"(old) : "r"(word), "r"(value) : "memory");
    return old;
}

static inline void amoswap_release(volatile uint32_t *word, uint32_t value)
{
    __asm__ volatile ("amoswap.w.rl zero, %1, (%0)" :: "r"(word), "r"(value) : "memory");
}

static inline void amomin(volatile uint32_t *word, int32_t value)
{
    __asm__ volatile ("amomin.w zero, %1, (%0)" :: "r"(word), "r"(value) : "memory");
}

static inline void amomax(volatile uint32_t *word, int32_t value)
{
    __asm__ volatile ("amomax.w zero, %1, (%0)" :: "r"(word), "r"(value) : "memory");
}

static inline void amoor(volatile uint32_t *word, uint32_t value)
{
    __asm__ volatile ("amoor.w zero, %1, (%0)" :: "r"(word), "r"(value) : "memory");
}

// LR/SC increment, retried until the SC succeeds.
static inline void lrsc_increment(volatile uint32_t *word)
{
    uint32_t value;
    uint32_t failed;
    __asm__ volatile (
        "1: lr.w %0, (%2)\n"
        "   addi %0, %0, 1\n"
        "   sc.w %1, %0, (%2)\n"
        "   bnez %1, 1b\n"
        : "=&r"(value), "=&r"(failed) : "r"(word) : "memory");
}

// Hart 0 increments raced's low half until hart 1 has checked ITERATIONS
// tagged stores; hart 1 stores its mismatch count in race_errors[phase - 1].
static void race(uint32_t hart, uint32_t phase)
{
    if (hart == 0) {
        while (race_done.value != phase) {
            if (phase == 1u) {
                amoadd(&raced.value, 1u);
            }
            else {
                lrsc_increment(&raced.value);
            }
        }
    }
    else if (hart == 1) {
        uint32_t errors = 0;
        for (uint32_t k = 1; k <= ITERATIONS; k++) {
            raced.value = k << 16;
            mh_fence();
            if ((raced.value >> 16) != k) {
                errors++;
            }
        }
        race_errors[phase - 1u].value = errors;
        mh_fence();
        race_done.value = phase;
    }
    mh_barrier(hart);
}

// The barriers order hart 1's store after the LR and before the SC. A
// reservation may be lost at any earlier point, including during the scan.
static uint32_t sc_after_peer_store(uint32_t hart)
{
    uint32_t prior = 0;
    const uint32_t peer_value = 0x12345678u;
    if (hart == 0u) {
        __asm__ volatile ("lr.w %0, (%1)" : "=r"(prior) : "r"(&raced.value) : "memory");
        // Reading the report places pressure on small caches without requiring eviction.
        const volatile unsigned char *report = (const volatile unsigned char *)MH_REPORT;
        for (unsigned offset = 0; offset < sizeof(*MH_REPORT); offset += sizeof(mh_line_t)) {
            (void)report[offset];
        }
    }
    mh_barrier(hart);
    if (hart == 1u) {
        raced.value = peer_value;
    }
    mh_barrier(hart);
    if (hart == 0u) {
        uint32_t failed;
        __asm__ volatile ("sc.w %0, %2, (%1)" : "=r"(failed) : "r"(&raced.value), "r"(prior) : "memory");
        return (failed == 0u) + (raced.value != peer_value);
    }
    return 0;
}

static void run(uint32_t hart)
{
    mh_barrier(hart);
    uint32_t start = cycles();
    for (uint32_t i = 0; i < ITERATIONS; i++) {
        amoadd(&amo_counter.value, 1u);
        lrsc_increment(&lrsc_counter.value);

        while (amoswap_acquire(&lock_word.value, 1u) != 0u) {
        }
        // A plain load/add/store is atomic only under the lock.
        locked_counter.value = locked_counter.value + 1u;
        amoswap_release(&lock_word.value, 0u);

        // Hart h offers -(h * 1000 + i) and h * 1000 + i.
        amomin(&minimum.value, -(int32_t)(hart * 1000u + i));
        amomax(&maximum.value, (int32_t)(hart * 1000u + i));
        amoor(&bits.value, 1u << ((hart * 8u + i) & 31u));

        amoadd(&shared_line[0], 2u);
        lrsc_increment(&shared_line[1]);
    }
    MH_REPORT->timing[hart][0] = cycles() - start;
    mh_barrier(hart);
    uint32_t reservation_errors = 0;
    if (PRISM_HART_COUNT >= 2u) {
        race(hart, 1u);
        race(hart, 2u);
        reservation_errors = sc_after_peer_store(hart);
    }

    if (hart == 0) {
        uint32_t harts = PRISM_HART_COUNT;
        uint32_t highest = (harts - 1u) * 1000u + ITERATIONS - 1u;
        uint32_t expected_bits = 0;
        for (uint32_t h = 0; h < harts; h++) {
            for (uint32_t i = 0; i < ITERATIONS; i++) {
                expected_bits |= 1u << ((h * 8u + i) & 31u);
            }
        }
        uint32_t observed[ROWS] = {
            amo_counter.value, lrsc_counter.value, locked_counter.value,
            minimum.value + maximum.value, bits.value, shared_line[0] + shared_line[1],
            race_errors[0].value, race_errors[1].value, reservation_errors
        };
        uint32_t expected[ROWS] = {
            harts * ITERATIONS, harts * ITERATIONS, harts * ITERATIONS,
            (uint32_t)(-(int32_t)highest) + highest, expected_bits, 3u * harts * ITERATIONS, 0, 0, 0
        };
        uint32_t errors = 0;
        for (uint32_t row = 0; row < ROWS; row++) {
            MH_REPORT->row[row].checksum = observed[row];
            MH_REPORT->row[row].participants = row >= RACE_ROW ? 2u : 1u;
            MH_REPORT->row[row].cycles = MH_REPORT->timing[0][0];
            MH_REPORT->row[row].samples = 1;
            if (observed[row] != expected[row]) {
                errors++;
                MH_REPORT->row[row].forbidden = 1;
            }
        }
        if (minimum.value != (uint32_t)(-(int32_t)highest) || maximum.value != highest) {
            errors++;
        }
        MH_REPORT->status = errors ? MH_BAD : MH_OK;
    }
}

int main(void)
{
    mh_report_init(2, ROWS);
    MH_REPORT->iterations = ITERATIONS;
    for (uint32_t row = 0; row < ROWS; row++) {
        mh_name(row, names[row]);
    }
    mh_start(run);
    return 0;
}
