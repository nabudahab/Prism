// The system_tb multihart_memory record starts every hart at the RAM base.
// Each hart fills its slice and sums the squares. Hart 0 waits for the
// completion flags before summing the partial results. Spike checks final RAM
// with stacks and the spin count masked.
// Run: make sim configs/duo.toml CASE=multihart_memory
#include <stdint.h>

#include "prism_memory_map.h"
#include "unchecked.h"

enum { WORDS_PER_HART = 8 };

static volatile uint32_t input[PRISM_HART_COUNT][WORDS_PER_HART];
static volatile uint32_t partial[PRISM_HART_COUNT];
static volatile uint32_t done[PRISM_HART_COUNT];
static volatile uint32_t total;
static volatile uint32_t spin_count PRISM_UNCHECKED;

void benchmark_hart(unsigned hart) {
    for (unsigned word = 0; word < WORDS_PER_HART; ++word) {
        input[hart][word] = 1 + hart * WORDS_PER_HART + word;
    }
    uint32_t sum = 0;
    for (unsigned word = 0; word < WORDS_PER_HART; ++word) {
        uint32_t value = input[hart][word];
        sum += value * value;
    }
    partial[hart] = sum;
    // Publish the partial result before its flag becomes visible to hart 0.
    __asm__ volatile("fence rw,w" ::: "memory");
    done[hart] = 1;
}

void benchmark_main(void) {
    benchmark_hart(0);
    // Keep a copy on hart 0's stack to exercise the stack mask as well.
    volatile uint32_t spins = 0;
    for (unsigned hart = 1; hart < PRISM_HART_COUNT; ++hart) {
        while (done[hart] == 0) {
            ++spins;
        }
    }
    __asm__ volatile("fence r,rw" ::: "memory");
    uint32_t sum = 0;
    for (unsigned hart = 0; hart < PRISM_HART_COUNT; ++hart) {
        sum += partial[hart];
    }
    total = sum;
    spin_count = spins;
}
