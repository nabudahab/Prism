#include <stdint.h>
#include "prism_memory_map.h"

static void report(const char *message)
{
    while (*message) {
        while (!(PRISM_UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        }
        PRISM_UART->tx = (uint8_t)*message++;
    }
}

int main(void)
{
#ifdef DDR_SWEEP
    // Leave 64 KiB at each end for the executing application and boot stacks.
    // Separate write and read passes evict dirty lines before checking them.
    volatile uint32_t *first = (volatile uint32_t *)(PRISM_RAM_BASE + 65536);
    volatile uint32_t *end = (volatile uint32_t *)(PRISM_RAM_BASE + PRISM_RAM_BYTES - 65536);
    for (volatile uint32_t *word = first; word < end; word++) {
        *word = (uint32_t)(uintptr_t)word ^ 0xa5a5a5a5;
    }
    __asm__ volatile ("fence rw,rw" ::: "memory");
    for (volatile uint32_t *word = first; word < end; word++) {
        if (*word != ((uint32_t)(uintptr_t)word ^ 0xa5a5a5a5)) {
            report("DDR SWEEP FAIL\n");
            return 1;
        }
    }
    report("DDR SWEEP PASS\n");
#endif
    // Consecutive powers of two expose aliases between row, bank and column
    // address bits. Start at 64 KiB to keep the uploaded program intact.
    for (uint32_t offset = 65536; offset < PRISM_RAM_BYTES; offset <<= 1) {
        volatile uint32_t *word = (volatile uint32_t *)(PRISM_RAM_BASE + offset);
        word[0] = offset;
        word[1] = ~offset;
    }
    __asm__ volatile ("fence rw,rw" ::: "memory");

    for (uint32_t offset = 65536; offset < PRISM_RAM_BYTES; offset <<= 1) {
        volatile uint32_t *word = (volatile uint32_t *)(PRISM_RAM_BASE + offset);
        if (word[0] != offset || word[1] != ~offset) {
            report("DDR ADDRESS FAIL\n");
            return 1;
        }
    }

    // The final 64 KiB below the top 64-KiB stack guard spans both halves
    // of each 64-bit beat. Store each lane separately and read full words.
    volatile uint8_t *bytes = (volatile uint8_t *)(PRISM_RAM_BASE + PRISM_RAM_BYTES - 131072);
    for (unsigned i = 0; i < 65536; i++) {
        bytes[i] = (uint8_t)(i ^ (i >> 8));
    }
    __asm__ volatile ("fence rw,rw" ::: "memory");
    volatile uint32_t *words = (volatile uint32_t *)bytes;
    for (unsigned i = 0; i < 65536; i += 4) {
        uint32_t expected = 0;
        for (unsigned lane = 0; lane < 4; lane++) {
            expected |= (uint32_t)(uint8_t)((i + lane) ^ (i >> 8)) << (8 * lane);
        }
        if (words[i / 4] != expected) {
            report("DDR LANES FAIL\n");
            return 1;
        }
    }

    words[0] = 0x02a00513; // addi a0,x0,42
    words[1] = 0x00008067; // jalr x0,0(ra)
    __asm__ volatile ("fence rw,rw\n\tfence.i" ::: "memory");
    if (((unsigned (*)(void))words)() != 42) {
        report("DDR FETCH FAIL\n");
        return 1;
    }
    report("DDR PASS\n");
    return 0;
}
