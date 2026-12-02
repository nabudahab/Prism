#include <stdint.h>
#include "prism_memory_map.h"

// ROM upload entry supplies the stack, cleared BSS and UART configuration.
int main(void)
{
    const char *message = "Hello from PlatformIO!\r\n";
    while (*message) {
        while (!(PRISM_UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        }
        PRISM_UART->tx = (unsigned char)*message++;
    }
    // Route GPIO A bit 0 to a board output. Load its initial level before
    // enabling the pad; the busy loop controls blink speed in CPU cycles.
    PRISM_GPIO_A->output = 0;
    PRISM_GPIO_A->output_enable = 1u;
    for (;;) {
        PRISM_GPIO_A->toggle = 1u;
        for (volatile uint32_t delay = 0; delay < 1000000u; ++delay) {
        }
    }
}
