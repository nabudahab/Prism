/* Default SoC-scope gate-level workload: a RAM-linked program started by
   benchmarks/start.S, which ends in masked WFI after benchmark_main returns.
   It sorts and checksums a pseudo-random array in RAM, then sends two bytes
   through the UART at a 16-cycle bit period and polls STATUS until TX is idle,
   so the CPU-to-peripheral MMIO crossing carries writes, reads and TX
   backpressure. The results stay in benchmark_status and benchmark_checksum. */
#include <stdint.h>
#include "prism_memory_map.h"
#include "soc_bench_bindings.h"
#include "../../benchmarks/common.h"

#define WORDS 48

static uint32_t values[WORDS];

static volatile uint32_t *uart(uint32_t offset)
{
    // Register accesses also work when the boot UART has no bench pin bindings.
#if defined(BENCH_UART_ADDRESS)
    return (volatile uint32_t *)(BENCH_UART_ADDRESS + offset);
#elif defined(BENCH_BOOT_UART_BASE)
    return (volatile uint32_t *)(BENCH_BOOT_UART_BASE + offset);
#else
#error "The default SoC gate-level program needs the uart bench role or a boot UART. Select a RAM test with PROGRAM."
#endif
}

void benchmark_main(void)
{
    uint32_t state = 0x2468ace1u;
    uint32_t checksum = 0;
    for (int i = 0; i < WORDS; i++) {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        values[i] = state;
    }
    for (int i = 1; i < WORDS; i++) {
        uint32_t key = values[i];
        int j = i - 1;
        while (j >= 0 && values[j] > key) {
            values[j + 1] = values[j];
            j--;
        }
        values[j + 1] = key;
    }
    for (int i = 0; i < WORDS; i++) {
        checksum = (checksum << 5 | checksum >> 27) ^ values[i];
    }
    benchmark_checksum = checksum;
    *uart(PRISM_UART_DIVIDER_OFFSET) = 16;
    *uart(PRISM_UART_TX_OFFSET) = 'O';
    *uart(PRISM_UART_TX_OFFSET) = 'K';
    while ((*uart(PRISM_UART_STATUS_OFFSET) & PRISM_UART_STATUS_TX_READY_MASK) == 0) {
    }
    benchmark_status = BENCHMARK_OK;
}
