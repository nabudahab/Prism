#include <stdint.h>
#include "prism_memory_map.h"

// Build against the running SoC's memory map. ROM upload entry supplies the
// stack, cleared BSS and UART configuration; poll TX_READY before each byte.

int main(void)
{
    const char *message = "Hello from an independent firmware project!\r\n";
    while (*message) {
        while (!(PRISM_UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        }
        PRISM_UART->tx = (unsigned char)*message++;
    }
    for (;;) {
    }
}
