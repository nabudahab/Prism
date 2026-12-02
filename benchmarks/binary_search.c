#include "common.h"
enum { ELEMENTS = 1024, QUERIES = 2048 };
static int32_t values[ELEMENTS], queries[QUERIES], answers[QUERIES];

static __attribute__((noinline)) int32_t binary_search(int32_t key) {
    unsigned begin = 0, end = ELEMENTS;
    while (begin < end) {
        unsigned middle = begin + ((end - begin) >> 1);
        if (values[middle] == key) {
            return (int32_t)middle;
        }
        if (values[middle] < key) {
            begin = middle + 1;
        }
        else {
            end = middle;
        }
    }
    return -1;
}

void benchmark_main(void) {
    for (unsigned i = 0; i < ELEMENTS; ++i) {
        values[i] = (int32_t)(3u * i + 7u);
    }
    // Even queries hit values[i >> 1]; odd queries fall between two values and miss.
    for (unsigned i = 0; i < QUERIES; ++i) {
        queries[i] = (int32_t)(3u * (i >> 1) + 7u + (i & 1u));
    }
    MEASURE_START();
    for (unsigned i = 0; i < QUERIES; ++i) {
        answers[i] = binary_search(queries[i]);
    }
    MEASURE_END();
    uint32_t checksum = 0, failed = 0;
    for (unsigned i = 0; i < QUERIES; ++i) {
        int32_t expected = (i & 1u) ? -1 : (int32_t)(i >> 1);
        failed |= answers[i] != expected;
        checksum += (uint32_t)answers[i];
    }
    benchmark_checksum = checksum;
    benchmark_status = failed ? 2 : BENCHMARK_OK;
}
