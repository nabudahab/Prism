// ROM handoff fixture: initialized data, cleared BSS, hart identity, interrupt
// masks and the resident trap vector determine GPIO A's success signature.
#include "prism_memory_map.h"
#include "soc_bench_bindings.h"
#include "riscv.h"

static volatile unsigned initialized = 7;
static volatile unsigned cleared;

int main(void) {
    unsigned vector = csr_read(mtvec);
    unsigned ok = initialized == 7 && cleared == 0 && csr_read(mie) == 0 &&
        (csr_read(mstatus) & 8) == 0 && csr_read(mhartid) == 0 &&
        vector >= PRISM_BOOT_ROM_BASE && vector < PRISM_BOOT_ROM_BASE + PRISM_BOOT_ROM_BYTES;
    BENCH_GPIO_A_REGS->output = ok ? 0xa5 : 0xee;
    return 0;
}
