#include "common.h"

enum { SIDE = 16 };
static uint32_t left[SIDE][SIDE], right[SIDE][SIDE], output[SIDE][SIDE];

/* A Zmmul or M build uses the multiply instruction. RV32I has neither and
   the fixture links no libgcc, so it multiplies using shifts and adds. */
static uint32_t multiply(uint32_t a, uint32_t b) {
#if defined(__riscv_zmmul) || defined(__riscv_mul)
    return a * b;
#else
    uint32_t product = 0;
    while (b) {
        if (b & 1u) {
            product += a;
        }
        a <<= 1;
        b >>= 1;
    }
    return product;
#endif
}

void benchmark_main(void) {
    for (unsigned row = 0; row < SIDE; ++row) {
        for (unsigned column = 0; column < SIDE; ++column) {
            left[row][column] = row + column + 1;
            right[row][column] = row + column + 1;
        }
    }

    MEASURE_START();
    for (unsigned row = 0; row < SIDE; ++row) {
        for (unsigned column = 0; column < SIDE; ++column) {
            uint32_t sum = 0;
            for (unsigned k = 0; k < SIDE; ++k) {
                sum += multiply(left[row][k], right[k][column]);
            }
            output[row][column] = sum;
        }
    }
    MEASURE_END();

    /* Independent oracle: sum(k=0..15) (row+k+1)(k+column+1)
       = 1496 + 136*row + 136*column + 16*row*column.
       Generate expected values by addition, without the measured multiply. */
    uint32_t checksum = 0, failed = 0;
    uint32_t row_start = 1496, column_step = 136;
    for (unsigned row = 0; row < SIDE; ++row) {
        uint32_t expected = row_start;
        for (unsigned column = 0; column < SIDE; ++column) {
            failed |= output[row][column] != expected;
            checksum += output[row][column];
            expected += column_step;
        }
        row_start += 136;
        column_step += 16;
    }
    benchmark_checksum = checksum;
    benchmark_status = failed ? 5 : BENCHMARK_OK;
}
