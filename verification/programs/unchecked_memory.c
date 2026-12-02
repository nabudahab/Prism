// Running sum plus one mcycle sample in .unchecked. In final RAM only the
// sample's word can differ from Spike. The csrr that reads mcycle differs in
// the one-hart retirement comparison, so the unchecked_memory record in
// system_tb sets reference = false and checks completion.
// Run: make sim configs/base.toml CASE=unchecked_memory
#include "riscv.h"
#include "unchecked.h"

static volatile uint32_t sum;
static volatile uint32_t cycle_sample PRISM_UNCHECKED;

void benchmark_main(void) {
    for (uint32_t term = 1; term <= 8; ++term) {
        sum += term;
    }
    cycle_sample = csr_read(mcycle);
}
