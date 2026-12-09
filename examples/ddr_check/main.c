#include <stdint.h>
#include "prism_memory_map.h"

static void print(const char *message)
{
    while (*message) {
        while (!(PRISM_UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        }
        PRISM_UART->tx = (uint8_t)*message++;
    }
}

static void print_offset(uint32_t offset)
{
    char text[11];
    static const char digits[] = "0123456789abcdef";
    for (unsigned i = 8; i > 0; --i) {
        text[i - 1] = digits[offset & 15];
        offset >>= 4;
    }
    text[8] = '\r';
    text[9] = '\n';
    text[10] = '\0';
    print(text);
}

// A probe at each MiB boundary leaves the uploaded image at RAM origin and
// the boot-service stacks at the top of RAM available during both passes.
int main(void)
{
    const uint32_t stride = UINT32_C(1) << 20;
    if (PRISM_RAM_BYTES < 2 * stride) {
        print("DDR check needs at least 2 MiB\r\n");
        return 1;
    }
    for (uint32_t offset = stride; offset <= PRISM_RAM_BYTES - stride; offset += stride) {
        volatile uint32_t *words = (volatile uint32_t *)(PRISM_RAM_BASE + offset);
        volatile uint8_t *bytes = (volatile uint8_t *)words;
        for (uint32_t i = 0; i < 4; ++i) {
            words[i] = offset ^ (UINT32_C(0x2468ace1) + i);
        }
        bytes[2] = UINT8_C(0xb7);
        bytes[15] = UINT8_C(0x5c);
    }
    __asm__ volatile ("fence rw, rw" ::: "memory");
    for (uint32_t offset = stride; offset <= PRISM_RAM_BYTES - stride; offset += stride) {
        volatile uint32_t *words = (volatile uint32_t *)(PRISM_RAM_BASE + offset);
        for (uint32_t i = 0; i < 4; ++i) {
            uint32_t expected = offset ^ (UINT32_C(0x2468ace1) + i);
            if (i == 0) {
                expected = (expected & UINT32_C(0xff00ffff)) | UINT32_C(0x00b70000);
            }
            if (i == 3) {
                expected = (expected & UINT32_C(0x00ffffff)) | UINT32_C(0x5c000000);
            }
            if (words[i] != expected) {
                print("DDR FAIL at byte offset ");
                print_offset(offset + 4 * i);
                return 1;
            }
        }
    }
    print("DDR PASS\r\n");
    return 0;
}
