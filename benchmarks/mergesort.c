#include "common.h"
enum { ELEMENTS = 1024 };
static int32_t values[ELEMENTS], scratch[ELEMENTS];

static void merge_sort(unsigned begin, unsigned end) {
    if (end - begin < 2) {
        return;
    }
    unsigned middle = begin + ((end - begin) >> 1);
    merge_sort(begin, middle);
    merge_sort(middle, end);
    unsigned left = begin, right = middle, output = begin;
    while (left < middle && right < end) {
        scratch[output++] = values[left] <= values[right] ? values[left++] : values[right++];
    }
    while (left < middle) {
        scratch[output++] = values[left++];
    }
    while (right < end) {
        scratch[output++] = values[right++];
    }
    for (unsigned i = begin; i < end; ++i) {
        values[i] = scratch[i];
    }
}

void benchmark_main(void) {
    // Odd multiplication permutes all 10-bit indices: unique signed values.
    for (unsigned i = 0; i < ELEMENTS; ++i) {
        values[i] = (int32_t)((i * 73u + 19u) & (ELEMENTS - 1u)) - 512;
    }
    MEASURE_START();
    merge_sort(0, ELEMENTS);
    MEASURE_END();
    uint32_t checksum = 0, failed = 0;
    for (unsigned i = 0; i < ELEMENTS; ++i) {
        failed |= values[i] != (int32_t)i - 512;
        checksum += (uint32_t)values[i];
    }
    benchmark_checksum = checksum;
    benchmark_status = failed ? 1 : BENCHMARK_OK;
}
