// RVWMO litmus bodies use aligned word loads/stores and the fences shown here.
// Each trial places zeroed lines between full-fenced, per-hart barriers.
// Seeded placement and skews vary ownership and arrivals. MP/SB memory pairs
// are adjacent instructions so a branch cannot start a drain between them.
// Run: make sim configs/duo.toml BENCH=system_tb CASE=coherent_litmus
// Run against Spike from RAM: make sim configs/duo.toml CASE=multihart_litmus
#include "multihart.h"

#ifndef LITMUS_ITERATIONS
#define LITMUS_ITERATIONS 256u
#endif
#ifndef LITMUS_SEED
#define LITMUS_SEED 0x13579bdfu
#endif

enum {
    CORR, COWR, CORW, COWW,
    MP, MP_FENCE, MP_LINE, MP_LINE_FENCE,
    SB, SB_FENCE, SB_LINE, SB_LINE_FENCE,
    LB, TWO_PLUS_TWO_W, R, R_FENCE, WRC, WRC_FENCE, IRIW, IRIW_FENCE,
    TESTS
};

static const char *const names[TESTS] = {
    "CoRR", "CoWR", "CoRW", "CoWW",
    "MP", "MP_fence", "MP_line", "MP_line_fence",
    "SB", "SB_fence", "SB_line", "SB_line_fence",
    "LB", "2+2W_fence", "R", "R_fence", "WRC", "WRC_fence", "IRIW", "IRIW_fence"
};

enum {
    HART0_OWNER, CROSSED_OWNERS, SHARED_READERS, OTHER_OWNER, PLACEMENTS
};

// Word offsets 16/20 are bytes 64/80, sets 4/5 with 128-byte alignment.
static volatile uint32_t locations[32] __attribute__((aligned(128)));
static volatile uint32_t placement_bins[TESTS][PLACEMENTS][16];
typedef struct {
    uint32_t first;
    uint32_t second;
    uint32_t start;
    uint32_t end;
} observation_t;
static volatile observation_t observed[MH_MAX_HARTS] __attribute__((aligned(16)));
static mh_line_t stop __attribute__((aligned(16)));

static uint32_t participants(uint32_t test)
{
    if (test >= IRIW) {
        return 4;
    }
    if (test >= WRC) {
        return 3;
    }
    return 2;
}

static uint32_t random_next(uint32_t *seed)
{
    // xorshift32 advances a private stream with shifts 13, 17 and 5.
    uint32_t value = *seed;
    value ^= value << 13;
    value ^= value >> 17;
    value ^= value << 5;
    *seed = value;
    return value;
}

static void skew(uint32_t *seed)
{
    uint32_t value = random_next(seed);
    // Up to 63 loop trips vary overlap independently on each hart.
    for (uint32_t delay = value & 63u; delay; delay--) {
        __asm__ volatile ("nop");
    }
}

static uint32_t packed_test(uint32_t test)
{
    return test == MP_LINE || test == MP_LINE_FENCE ||
        test == SB_LINE || test == SB_LINE_FENCE;
}

static void place(uint32_t test, uint32_t hart, uint32_t placement, uint32_t choice)
{
    volatile uint32_t *x = &locations[16];
    volatile uint32_t *y = &locations[packed_test(test) ? 17 : 20];
    uint32_t x_owner = 0;
    uint32_t y_owner = 0;
    if (placement == CROSSED_OWNERS) {
        x_owner = 1;
    }
    else if (placement == OTHER_OWNER) {
        x_owner = PRISM_HART_COUNT > 2 ? 2u + choice % (PRISM_HART_COUNT - 2u) : 1u;
        y_owner = x_owner;
    }
    if (packed_test(test)) {
        y_owner = x_owner;
    }
    if (hart == x_owner) {
        *x = 0;
    }
    if (hart == y_owner) {
        *y = 0;
    }
    mh_barrier(hart);
    // Reading from both participants leaves SHARED copies before issue.
    if (placement == SHARED_READERS && hart < 2) {
        uint32_t warm_x = *x;
        uint32_t warm_y = *y;
        __asm__ volatile ("" : : "r" (warm_x), "r" (warm_y) : "memory");
    }
    mh_barrier(hart);
}

static void body(uint32_t test, uint32_t hart)
{
    volatile uint32_t *x = &locations[16];
    volatile uint32_t *y = &locations[packed_test(test) ? 17 : 20];
    uint32_t first = 0;
    uint32_t second = 0;
    uint32_t start = cycles();

    switch (test) {
        case CORR: {
            if (hart == 0) {
                *x = 1;
                *x = 2;
            }
            else if (hart == 1) {
                first = *x;
                second = *x;
            }
            break;
        }

        case COWR: {
            if (hart == 0) {
                *x = 1;
                first = *x;
            }
            else if (hart == 1) {
                *x = 2;
            }
            break;
        }

        case CORW: {
            if (hart == 0) {
                first = *x;
                *x = 2;
            }
            else if (hart == 1) {
                *x = 1;
            }
            break;
        }

        case COWW: {
            if (hart == 0) {
                *x = 1;
                *x = 2;
            }
            else if (hart == 1) {
                first = *x;
            }
            break;
        }

        case MP:
        case MP_LINE:
        case MP_FENCE:
        case MP_LINE_FENCE: {
            if (hart == 0) {
                if (test == MP_FENCE || test == MP_LINE_FENCE) {
                    __asm__ volatile (".balign 8\n\tsw %2, 0(%0)\n\tfence w, w\n\tsw %2, 0(%1)"
                        : : "r" (x), "r" (y), "r" (1u) : "memory");
                }
                else {
                    __asm__ volatile (".balign 8\n\tsw %2, 0(%0)\n\tsw %2, 0(%1)"
                        : : "r" (x), "r" (y), "r" (1u) : "memory");
                }
            }
            else if (hart == 1) {
                if (test == MP_FENCE || test == MP_LINE_FENCE) {
                    __asm__ volatile (".balign 8\n\tlw %0, 0(%2)\n\tfence r, r\n\tlw %1, 0(%3)"
                        : "=&r" (first), "=&r" (second) : "r" (y), "r" (x) : "memory");
                }
                else {
                    __asm__ volatile (".balign 8\n\tlw %0, 0(%2)\n\tlw %1, 0(%3)"
                        : "=&r" (first), "=&r" (second) : "r" (y), "r" (x) : "memory");
                }
            }
            break;
        }

        case SB:
        case SB_LINE:
        case SB_FENCE:
        case SB_LINE_FENCE: {
            if (hart < 2) {
                volatile uint32_t *store = hart == 0 ? x : y;
                volatile uint32_t *load = hart == 0 ? y : x;
                if (test == SB_FENCE || test == SB_LINE_FENCE) {
                    __asm__ volatile (".balign 8\n\tsw %3, 0(%1)\n\tfence rw, rw\n\tlw %0, 0(%2)"
                        : "=&r" (first) : "r" (store), "r" (load), "r" (1u) : "memory");
                }
                else {
                    __asm__ volatile (".balign 8\n\tsw %3, 0(%1)\n\tlw %0, 0(%2)"
                        : "=&r" (first) : "r" (store), "r" (load), "r" (1u) : "memory");
                }
            }
            break;
        }

        case LB: {
            if (hart == 0) {
                first = *y;
                *x = 1;
            }
            else if (hart == 1) {
                first = *x;
                *y = 1;
            }
            break;
        }

        case TWO_PLUS_TWO_W: {
            if (hart == 0) {
                *x = 1;
                __asm__ volatile ("fence w, w" ::: "memory");
                *y = 2;
            }
            else if (hart == 1) {
                *y = 1;
                __asm__ volatile ("fence w, w" ::: "memory");
                *x = 2;
            }
            break;
        }

        case R:
        case R_FENCE: {
            // TODO (user exercise): implement the 2-hart RVWMO "R" litmus test.
            //   Hart 0: *x = 1; [fence w, w for R_FENCE]; *y = 1;
            //   Hart 1: *y = 2; [fence rw, rw (or w, r) for R_FENCE]; first = *x;
            // Use inline assembly with `.balign 8` and adjacent memory ops (like
            // MP/SB above) so the compiler does not insert branches between them.
            break;
        }

        case WRC:
        case WRC_FENCE: {
            if (hart == 0) {
                *x = 1;
            }
            else if (hart == 1) {
                first = *x;
                if (test == WRC_FENCE) {
                    __asm__ volatile ("fence r, w" ::: "memory");
                }
                *y = 1;
            }
            else if (hart == 2) {
                first = *y;
                if (test == WRC_FENCE) {
                    __asm__ volatile ("fence r, r" ::: "memory");
                }
                second = *x;
            }
            break;
        }

        case IRIW:
        case IRIW_FENCE: {
            if (hart == 0) {
                *x = 1;
            }
            else if (hart == 1) {
                *y = 1;
            }
            else if (hart == 2) {
                first = *x;
                if (test == IRIW_FENCE) {
                    __asm__ volatile ("fence r, r" ::: "memory");
                }
                second = *y;
            }
            else if (hart == 3) {
                first = *y;
                if (test == IRIW_FENCE) {
                    __asm__ volatile ("fence r, r" ::: "memory");
                }
                second = *x;
            }
            break;
        }
    }
    uint32_t end = cycles();
    observed[hart].first = first;
    observed[hart].second = second;
    observed[hart].start = start;
    observed[hart].end = end;
}

static void collect(uint32_t test, uint32_t iteration, uint32_t placement)
{
    uint32_t a = observed[0].first;
    uint32_t b = observed[1].first;
    uint32_t c = observed[1].second;
    uint32_t x = locations[16];
    uint32_t y = locations[20];
    uint32_t outcome = 0;
    uint32_t forbidden = 0;
    uint32_t allowed = 0;

    switch (test) {
        case CORR: {
            outcome = 3u * b + c;
            forbidden = b > c || b > 2 || c > 2;
            break;
        }

        case COWR: {
            outcome = a;
            forbidden = a == 0 || a > 2;
            break;
        }

        case CORW: {
            outcome = 3u * a + x;
            forbidden = (a == 1 && x == 1) || a > 1 || (x != 1 && x != 2);
            break;
        }

        case COWW: {
            outcome = 3u * b + x;
            forbidden = x != 2 || b > 2;
            break;
        }

        case MP:
        case MP_LINE:
        case MP_FENCE:
        case MP_LINE_FENCE: {
            outcome = 2u * b + c;
            forbidden = b > 1 || c > 1 ||
                ((test == MP_FENCE || test == MP_LINE_FENCE) && outcome == 2);
            allowed = outcome == 2 && !forbidden;
            break;
        }

        case SB:
        case SB_LINE:
        case SB_FENCE:
        case SB_LINE_FENCE:
        case LB: {
            outcome = 2u * a + b;
            forbidden = a > 1 || b > 1 ||
                ((test == SB_FENCE || test == SB_LINE_FENCE) && outcome == 0);
            allowed = !forbidden && (test == LB ? outcome == 3 : outcome == 0);
            break;
        }

        case TWO_PLUS_TWO_W: {
            outcome = 2u * (x == 2) + (y == 2);
            forbidden = outcome == 0 || (x != 1 && x != 2) || (y != 1 && y != 2);
            break;
        }

        case R:
        case R_FENCE: {
            // TODO (user exercise): classify the "R" outcome from Hart 1's load
            // `b` (value read from x, expected 0 or 1) and final memory `y`
            // (expected 1 or 2).
            // - Interesting weak outcome: y == 2 && b == 0
            //   (W0(x)=1 -ppo-> W0(y)=1 -co-> W1(y)=2 -ppo-> R1(x)=0 -fr-> W0(x)=1)
            // - Set `outcome` to a 2-bit bin index from (y == 2) and b.
            // - Set `forbidden` on impossible values OR (test == R_FENCE && y == 2 && b == 0).
            // - Set `allowed` when !forbidden && (y == 2 && b == 0).
            outcome = 0;
            forbidden = 0;
            allowed = 0;
            break;
        }

        case WRC:
        case WRC_FENCE: {
            outcome = 4u * b + 2u * observed[2].first + observed[2].second;
            forbidden = b > 1 || observed[2].first > 1 || observed[2].second > 1 ||
                (test == WRC_FENCE && outcome == 6);
            allowed = outcome == 6 && !forbidden;
            break;
        }

        case IRIW:
        case IRIW_FENCE: {
            outcome = 8u * observed[2].first + 4u * observed[2].second +
                2u * observed[3].first + observed[3].second;
            forbidden = observed[2].first > 1 || observed[2].second > 1 ||
                observed[3].first > 1 || observed[3].second > 1 ||
                (test == IRIW_FENCE && outcome == 10);
            allowed = outcome == 10 && !forbidden;
            break;
        }
    }

    MH_REPORT->row[test].bins[outcome & 15u]++;
    placement_bins[test][placement][outcome & 15u]++;
    MH_REPORT->row[test].samples++;
    MH_REPORT->row[test].allowed += allowed;
    MH_REPORT->row[test].forbidden += forbidden;
    if (forbidden) {
        MH_REPORT->reserved[0] = placement;
        MH_REPORT->first_test = test;
        MH_REPORT->first_iteration = iteration;
        MH_REPORT->first_outcome = outcome;
        for (uint32_t hart = 0; hart < PRISM_HART_COUNT; hart++) {
            MH_REPORT->timing[hart][0] = observed[hart].start;
            MH_REPORT->timing[hart][1] = observed[hart].end;
            MH_REPORT->observed[hart][0] = observed[hart].first;
            MH_REPORT->observed[hart][1] = observed[hart].second;
        }
        stop.value = 1;
    }
}

static void run(uint32_t hart)
{
    // The golden-ratio mix separates the four deterministic per-hart seeds.
    uint32_t seed = LITMUS_SEED ^ ((hart + 1u) * 0x9e3779b9u);
    uint32_t placement_seed = LITMUS_SEED;
    for (uint32_t test = 0; test < TESTS; test++) {
        if (MH_REPORT->harts < participants(test)) {
            continue;
        }
        for (uint32_t iteration = 0; iteration < LITMUS_ITERATIONS; iteration++) {
            // Every hart advances the same placement stream independently.
            uint32_t choice = random_next(&placement_seed);
            uint32_t placement = choice & (PLACEMENTS - 1u);
            place(test, hart, placement, choice >> 2);
            skew(&seed);
            body(test, hart);
            mh_barrier(hart);
            if (hart == 0) {
                collect(test, iteration, placement);
            }
            // Collection finishes before any hart resets or overwrites a sample.
            mh_barrier(hart);
            if (stop.value) {
                break;
            }
        }
        if (stop.value) {
            break;
        }
    }
    mh_barrier(hart);
    if (hart == 0) {
        MH_REPORT->status = stop.value ? MH_BAD : MH_OK;
    }
}

int main(void)
{
    mh_report_init(1, TESTS);
    MH_REPORT->iterations = LITMUS_ITERATIONS;
    MH_REPORT->seed = LITMUS_SEED;
    for (uint32_t test = 0; test < TESTS; test++) {
        mh_name(test, names[test]);
        MH_REPORT->row[test].participants = participants(test);
    }
    mh_start(run);
    return 0;
}
