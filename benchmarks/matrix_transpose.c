#include "common.h"
enum { SIDE = 32 };
static uint32_t input[SIDE][SIDE], output[SIDE][SIDE];

static uint32_t value_at(unsigned row, unsigned column) {
    return UINT32_C(0x13570000) ^ (row << 8) ^ column;
}

void benchmark_main(void) {
    for (unsigned row = 0; row < SIDE; ++row) {
        for (unsigned column = 0; column < SIDE; ++column) {
            input[row][column] = value_at(row, column);
        }
    }
    MEASURE_START();
    for (unsigned row = 0; row < SIDE; ++row) {
        for (unsigned column = 0; column < SIDE; ++column) {
            output[column][row] = input[row][column];
        }
    }
    MEASURE_END();
    uint32_t checksum = 0, failed = 0;
    for (unsigned row = 0; row < SIDE; ++row) {
        for (unsigned column = 0; column < SIDE; ++column) {
            failed |= output[column][row] != value_at(row, column);
            checksum += output[column][row];
        }
    }
    benchmark_checksum = checksum;
    benchmark_status = failed ? 3 : BENCHMARK_OK;
}
