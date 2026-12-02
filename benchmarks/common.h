#ifndef PRISM_BENCHMARK_COMMON_H
#define PRISM_BENCHMARK_COMMON_H
#include <stdint.h>

void benchmark_main(void);
/* Secondary harts call this hook on their private stacks. The weak default returns. */
void benchmark_hart(unsigned hart);

#define BENCHMARK_OK UINT32_C(0x600d600d)
/* These define, not declare, the result words the harness reads by ELF
   symbol, so include this header from one C file per program. */
volatile uint32_t benchmark_status;
volatile uint32_t benchmark_checksum;
/* The stream harness uses these labels as retirement boundaries. The minimal
   runner replaces the macros with CSR snapshots, with different overhead. */
#define MEASURE_START() __asm__ volatile(".global benchmark_start\nbenchmark_start:" ::: "memory")
#define MEASURE_END() __asm__ volatile(".global benchmark_end\nbenchmark_end:" ::: "memory")
#endif
