// ROM/MSIP workload support for up to four harts. Each hart writes its own
// barrier flag; full fences publish work before arrival and acquire peers'
// work after arrival. system_tb CHECK_FIXTURE=0 prints the RAM report after
// every hart halts and flushes. Keep application BSS below RAM + 0xc000.
#ifndef PRISM_MULTIHART_H
#define PRISM_MULTIHART_H
#include <stdint.h>
#include "prism_memory_map.h"
#include "riscv.h"
#include "trap.h"

#define MH_MAX_HARTS 4u
#define MH_REPORT_OFFSET 0xc000u
#define MH_OK 0x600d600du
#define MH_BAD 0xbad00001u

typedef struct {
    volatile uint32_t value;
    uint32_t padding[3];
} mh_line_t;

typedef struct {
    char name[32];
    uint32_t bins[16];
    uint32_t forbidden;
    uint32_t cycles;
    uint32_t checksum;
    uint32_t participants;
    uint32_t allowed;
    uint32_t samples;
    uint32_t padding[2];
} mh_row_t;

typedef struct {
    uint32_t magic;
    uint32_t status;
    uint32_t kind; // 1: litmus histograms; 2: kernel cycle counts.
    uint32_t rows;
    uint32_t harts;
    uint32_t iterations;
    uint32_t seed;
    uint32_t first_test;
    uint32_t first_iteration;
    uint32_t first_outcome;
    uint32_t timing[MH_MAX_HARTS][2];
    uint32_t observed[MH_MAX_HARTS][2];
    uint32_t reserved[38];
    mh_row_t row[24];
} mh_report_t;

_Static_assert(sizeof(mh_row_t) == 128, "system_tb report row ABI");
_Static_assert(__builtin_offsetof(mh_report_t, row) == 256, "system_tb report header ABI");
_Static_assert(PRISM_HART_COUNT >= 1 && PRISM_HART_COUNT <= MH_MAX_HARTS, "one to four harts");

#define MH_REPORT ((volatile mh_report_t *)(uintptr_t)(PRISM_RAM_BASE + MH_REPORT_OFFSET))

static mh_line_t mh_arrived[MH_MAX_HARTS] __attribute__((aligned(16)));
static void (*volatile mh_worker)(uint32_t);

static inline void mh_fence(void)
{
    __asm__ volatile ("fence rw, rw" ::: "memory");
}

static void mh_barrier(uint32_t hart)
{
    uint32_t phase = mh_arrived[hart].value + 1u;
    mh_fence();
    mh_arrived[hart].value = phase;
    for (uint32_t peer = 0; peer < PRISM_HART_COUNT; peer++) {
        while (mh_arrived[peer].value < phase) {
        }
    }
    mh_fence();
}

static void mh_finish(void)
{
    mh_fence();
    csr_write(mie, 0);
    for (;;) {
        wfi();
    }
}

void software_irq_handler(void)
{
    mh_fence();
    mh_worker((uint32_t)csr_read(mhartid));
    mh_finish();
}

static void mh_start(void (*worker)(uint32_t))
{
    mh_worker = worker;
    for (uint32_t hart = 1; hart < PRISM_HART_COUNT; hart++) {
        prism_wake_hart(hart);
    }
    worker(0);
    mh_finish();
}

static void mh_report_init(uint32_t kind, uint32_t rows)
{
    volatile uint32_t *words = (volatile uint32_t *)MH_REPORT;
    for (uint32_t i = 0; i < sizeof(mh_report_t) / sizeof(uint32_t); i++) {
        words[i] = 0;
    }
    MH_REPORT->magic = 0x4d485250u; // MHRP: system_tb RAM report ABI.
    MH_REPORT->kind = kind;
    MH_REPORT->rows = rows;
    MH_REPORT->harts = PRISM_HART_COUNT;
}

static void mh_name(uint32_t row, const char *name)
{
    uint32_t i = 0;
    while (name[i] && i < sizeof(MH_REPORT->row[row].name) - 1u) {
        MH_REPORT->row[row].name[i] = name[i];
        i++;
    }
    MH_REPORT->row[row].name[i] = 0;
}
#endif
