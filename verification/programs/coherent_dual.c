// ROM-booted two-hart application with private stacks and per-hart MSIP jobs.
// Shared words at RAM_BASE + 0x4000 hold Peterson, ping-pong and false-sharing
// results. The mailbox at shared offset 0x400 holds one worker/argument per hart.
// Fences order synchronization flags and the shared data they publish.
// Create local/bench.toml as in "Two-hart shared-memory program" in docs/verification.md.
// Run: make sim configs/duo.toml BENCH=local/bench.toml PROGRAM=verification/programs/coherent_dual.c
#include <stdint.h>
#include "prism_memory_map.h"
#include "soc_bench_bindings.h"
#include "riscv.h"
#include "trap.h"

#define ITERATIONS 64u
#define MESSAGES 64u
#define SHARED_LINES 4u
#define SHARED_BASE (PRISM_RAM_BASE + 0x4000u)
#define WORD(offset) (*(volatile uint32_t *)(uintptr_t)(SHARED_BASE + (offset)))

// Monotonic phases let either hart enter the next phase while its peer is
// leaving this barrier. Each hart writes only its own phase word, starting
// at shared offset 0x100 with a 16-byte cache-line stride.
static void barrier(uint32_t hart, uint32_t phase)
{
    fence();
    WORD(0x100u + 16u * hart) = phase;
    while (WORD(0x100u + 16u * (hart ^ 1u)) < phase) {
    }
    fence();
}

static void peterson(uint32_t hart, uint32_t stride, uint32_t base)
{
    uint32_t peer = hart ^ 1u;
    for (uint32_t i = 0; i < ITERATIONS; i++) {
        WORD(base + stride * hart) = 1;
        WORD(base + 2u * stride) = peer;
        // Publish this hart's flag and turn before polling the peer.
        fence();
        while (WORD(base + stride * peer) && WORD(base + 2u * stride) == peer) {
        }
        fence();
        // Separate load/add/store instructions must execute under exclusion.
        uint32_t value = WORD(base + 3u * stride);
        WORD(base + 3u * stride) = value + 1;
        // Publish the critical-section update before releasing the lock.
        fence();
        WORD(base + stride * hart) = 0;
    }
}

static uint32_t response(uint32_t value)
{
    return (value * 3u) ^ 0xa5a55a5au;
}

static void coherent_worker(uint32_t hart)
{
    uint32_t errors = 0;
    uint32_t checksum = 0;
    barrier(hart, 1);
    // stride=4 places both flags, turn and counter in one 16-byte line.
    peterson(hart, 4, 0);
    barrier(hart, 2);
    // The packed counter is the fourth word, at shared offset 0x0c.
    if (WORD(12) != 2u * ITERATIONS) {
        errors |= 1;
    }
    barrier(hart, 3);
    // stride=16 gives each Peterson word its own coherent line.
    peterson(hart, 16, 0x40);
    barrier(hart, 4);
    // The separate counter is three lines past the 0x40 flag, at 0x70.
    if (WORD(0x70) != 2u * ITERATIONS) {
        errors |= 2;
    }
    barrier(hart, 5);

    // Request sequence/payload occupy 0x140/0x144; reply sequence/payload occupy
    // 0x150/0x154. A reply acknowledges consumption so the sender can reuse the slot.
    for (uint32_t sequence = 1; sequence <= MESSAGES; sequence++) {
        uint32_t value = sequence * 17u + 0x1234u;
        if (hart == 0) {
            WORD(0x144) = value;
            fence();
            WORD(0x140) = sequence;
            while (WORD(0x150) != sequence) {
            }
            fence();
            uint32_t answer = WORD(0x154);
            if (answer != response(value)) {
                errors |= 4;
            }
            checksum += answer;
        }
        else {
            while (WORD(0x140) != sequence) {
            }
            fence();
            uint32_t received = WORD(0x144);
            if (received != value) {
                errors |= 4;
            }
            uint32_t answer = response(received);
            WORD(0x154) = answer;
            fence();
            WORD(0x150) = sequence;
            checksum += answer;
        }
    }
    barrier(hart, 6);

    // Lines start at 0x200 with a 16-byte stride. Each beat holds one word per
    // hart; the inverse values start eight bytes later, at 0x208.
    for (uint32_t iteration = 1; iteration <= ITERATIONS; iteration++) {
        for (uint32_t line = 0; line < SHARED_LINES; line++) {
            uint32_t value = 0x51000000u + (hart << 20) + (line << 12) + iteration;
            WORD(0x200u + 16u * line + 4u * hart) = value;
            WORD(0x208u + 16u * line + 4u * hart) = ~value;
        }
    }
    barrier(hart, 7);
    for (uint32_t line = 0; line < SHARED_LINES; line++) {
        uint32_t peer = hart ^ 1u;
        uint32_t expected = 0x51000000u + (peer << 20) + (line << 12) + ITERATIONS;
        if (WORD(0x200u + 16u * line + 4u * peer) != expected ||
                WORD(0x208u + 16u * line + 4u * peer) != ~expected) {
            errors |= 8;
        }
    }

    // Each hart's 16-byte result line starts at 0x300: identity, status,
    // checksum and final phase occupy offsets 0, 4, 8 and 12 within it.
    WORD(0x300u + 16u * hart) = 0xc001cafeu ^ hart;
    WORD(0x308u + 16u * hart) = checksum;
    WORD(0x30cu + 16u * hart) = 7;
    WORD(0x304u + 16u * hart) = errors ? (0xbad00000u | errors) : 0x600d600du;
}

typedef struct {
    void (*worker)(uint32_t);
    uint32_t arg;
} mailbox_t;

#define MAILBOX ((volatile mailbox_t *)(uintptr_t)(SHARED_BASE + 0x400u))

void software_irq_handler(void)
{
    uint32_t hart = csr_read(mhartid);
    // Handler entry/return counters occupy 0x340/0x344 with a 16-byte hart stride.
    WORD(0x340u + 16u * hart)++;
    // Offset 0x398 latches an entry with MSTATUS.MIE (bit 3) or this hart's MSIP set.
    if ((csr_read(mstatus) & 8u) || (BENCH_IRQ_REGS->msip & (1u << hart))) {
        WORD(0x398) = 1;
    }
    MAILBOX[hart].worker(MAILBOX[hart].arg);
    fence();
    WORD(0x344u + 16u * hart)++;
}

static void submit(uint32_t hart, void (*worker)(uint32_t), uint32_t arg)
{
    MAILBOX[hart].worker = worker;
    MAILBOX[hart].arg = arg;
    prism_wake_hart(hart);
}

static void sequential_worker(uint32_t arg)
{
    // Offset 0x380 is the sum of the sequential job arguments.
    WORD(0x380) += arg;
}

static void queued_worker(uint32_t arg)
{
    // Offsets 0x384/0x388/0x38c hold invocation count, first argument and release.
    // The release word keeps the first job active while another MSIP is pending.
    WORD(0x384)++;
    if (WORD(0x384) == 1) {
        WORD(0x388) = arg;
        while (!WORD(0x38c)) {
        }
    }
}

static void self_worker(uint32_t arg)
{
    // Offset 0x394 reports the argument delivered to hart 0's self-submitted job.
    WORD(0x394) = arg;
}

static void final_worker(uint32_t hart)
{
    // Offset 0x390 identifies the hart entering terminal WFI.
    WORD(0x390) = hart;
    csr_write(mie, 0);
    for (;;) {
        wfi();
    }
}

int main(void)
{
    // Main-entry counters start at 0x360 with a 16-byte hart stride.
    // Handler returns are at 0x344 for hart 0 and 0x354 for hart 1.
    WORD(0x360u + 16u * csr_read(mhartid))++;
    submit(1, coherent_worker, 1);
    coherent_worker(0);
    while (WORD(0x354) != 1) {
    }
    fence();

    for (uint32_t job = 1; job <= 3; job++) {
        submit(1, sequential_worker, job);
        while (WORD(0x354) != job + 1) {
        }
        fence();
    }

    submit(1, queued_worker, 0x12345678u);
    while (WORD(0x388) != 0x12345678u) {
    }
    // The target acknowledges before entering queued_worker. This wake stays
    // pending while its first invocation waits, and runs once after mret.
    prism_wake_hart(1);
    WORD(0x38c) = 1;
    while (WORD(0x354) != 6) {
    }
    fence();

    csr_set(mie, 1u << IRQ_SOFTWARE);
    csr_set(mstatus, 8u); // MIE is bit 3.
    submit(0, self_worker, 0xabcdef01u);
    while (WORD(0x344) != 1) {
    }

    submit(1, final_worker, 1);
    while (WORD(0x390) != 1) {
    }
    csr_write(mie, 0);
    for (;;) {
        wfi();
    }
}
