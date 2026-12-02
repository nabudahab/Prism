#include "prism_memory_map.h"
#include "riscv.h"
#include "trap.h"
#include "prism_irq_handlers.h"

// Self-checking test for the system_tb application_interrupts cases: timer, GPIO,
// SPI and UART handlers called through the boot service. The GPIO input must
// loop back output bit 0; send R on UART after the READY_RX prompt.
#ifndef IRQ_TIMER_TICKS
#define IRQ_TIMER_TICKS 1000000u
#endif

volatile uint32_t timer_hits;
volatile uint32_t gpio_hits;
volatile uint32_t uart_hits;
volatile uint32_t spi_hits;
volatile uint32_t received_byte;
volatile uint32_t failures;
volatile uint32_t result;

static void put_char(char value)
{
    while (!(PRISM_UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
    }
    PRISM_UART->tx = (uint8_t)value;
}
static void put_text(const char *text)
{
    while (*text) {
        put_char(*text++);
    }
}
static void put_hex(uint32_t value)
{
    for (unsigned shift = 32; shift; shift -= 4) {
        put_char("0123456789abcdef"[(value >> (shift - 4)) & 15]);
    }
}
static uint64_t time_now(void)
{
    // Retry if the high half rolls over during the split RV32 read.
    uint32_t high;
    uint32_t low;
    uint32_t check;
    do {
        high = PRISM_TIMER->mtime_high;
        low = PRISM_TIMER->mtime_low;
        check = PRISM_TIMER->mtime_high;
    } while (high != check);
    return ((uint64_t)high << 32) | low;
}
static void arm_timer(uint64_t deadline)
{
    // Keep the split compare update from transiently installing an early time.
    PRISM_TIMER->mtimecmp_low = UINT32_MAX;
    PRISM_TIMER->mtimecmp_high = (uint32_t)(deadline >> 32);
    PRISM_TIMER->mtimecmp_low = (uint32_t)deadline;
}

/* The SDK declares the external callbacks for this SoC in prism_irq_handlers.h.
 * The boot service's trap entry preserves registers and executes MRET; follow trap.h's handler
 * obligations. Acknowledge the device before returning: the boot service completes the
 * controller claim afterward, and a held device level would be claimed again.
 */
void timer_irq_handler(void)
{
    ++timer_hits;
    // Timer IRQ is a level (mtime >= mtimecmp); move the deadline away to
    // acknowledge this one-shot event. It bypasses the external IRQ controller.
    arm_timer(UINT64_MAX);
}
void spi_irq_handler(void)
{
    // W1C COMPLETE consumes the receive-valid flag and drops the SPI IRQ level.
    PRISM_SPI->irq_pending = PRISM_SPI_IRQ_PENDING_COMPLETE_MASK;
    ++spi_hits;
}
void gpio_a_irq_handler(void)
{
    if (spi_hits != 1) {
        ++failures; // SPI has higher priority.
    }
    // W1C the observed edge flags; the output latch may remain high afterward.
    PRISM_GPIO_A->irq_pending = PRISM_GPIO_A->irq_pending;
    ++gpio_hits;
}
void uart_irq_handler(void)
{
    uint32_t pending = PRISM_UART->irq_pending;
    // RX_VALID clears by consuming RX. The IRQ_PENDING W1C below clears the
    // sampled TX_COMPLETE/error flags; writing its RX_VALID bit has no effect.
    if (pending & PRISM_UART_IRQ_PENDING_RX_VALID_MASK) {
        received_byte = PRISM_UART->rx;
    }
    PRISM_UART->irq_pending = pending;
    ++uart_hits;
}

int main(void)
{
    csr_write(mcountinhibit, 0);
    // Divider is peripheral clocks per bit: 100 MHz / 115200 rounds to 868.
    // This clock assumption also applies when main is reached by a boot-service restart.
    PRISM_UART->divider = 868;
    // Set safe output values before enabling pads, then select/clear GPIO edges.
    PRISM_GPIO_A->output = 0;
    PRISM_GPIO_A->output_enable = 0xff;
    PRISM_GPIO_A->irq_rise = 1;
    PRISM_GPIO_A->irq_pending = 0xff;
    // Enable level 1: each device's IRQ_ENABLE gates its own pending events.
    // GPIO/SPI events accumulate here while controller/CPU entry stays masked.
    PRISM_GPIO_A->irq_enable = 1;
    PRISM_SPI->irq_enable = 1;
    PRISM_SPI->data = 0xa5;
    while (!(PRISM_SPI->status & PRISM_SPI_STATUS_RX_VALID_MASK)) {
    }
    PRISM_GPIO_A->set = 1; // board pad/simulation loopback generates the input edge
    while (!(PRISM_GPIO_A->irq_pending & 1)) {
    }
    PRISM_IRQ->priority_0 = 1;
    PRISM_IRQ->priority_3 = 12;
    // Enable level 2: ENABLE_SET sets the controller's ENABLE source masks.
    // The pending SPI source wins over GPIO because its priority is greater.
    PRISM_IRQ->enable_set = PRISM_IRQ_GPIO_A_MASK | PRISM_IRQ_SPI_MASK | PRISM_IRQ_UART_MASK;
#ifdef IRQ_HAZARD3
    // Hazard3 XH3IRQ profile: enable its native external input zero. 0xbe0 is
    // MEIEA; index field [4:0] = 0 selects IRQs 0-15 and bit 16 enables IRQ 0.
    csr_write(0xbe0, UINT32_C(1) << 16);
#endif
    // Enable level 3: mie.MEIE selects machine external interrupts and
    // mstatus.MIE (bit 3) permits trap entry globally. Both are required.
    csr_set(mie, UINT32_C(1) << IRQ_EXTERNAL);
    csr_set(mstatus, 8);
    while (!gpio_hits || !spi_hits) {
    }
    if (PRISM_IRQ->pending & PRISM_IRQ_SPI_MASK) {
        ++failures;
    }
    // Timer has its own machine cause: program mtimecmp, then enable mie.MTIE.
    arm_timer(time_now() + IRQ_TIMER_TICKS);
    csr_set(mie, UINT32_C(1) << IRQ_TIMER);
    while (!timer_hits) {
    }
    // Clear old TX/error flags before enabling TX_COMPLETE for this byte.
    // 14 = TX_COMPLETE | OVERRUN | FRAME_ERROR (IRQ_PENDING bits 1-3).
    PRISM_UART->irq_pending = 14;
    PRISM_UART->irq_enable = PRISM_UART_IRQ_ENABLE_TX_COMPLETE_MASK;
    put_char('U');
    while (!uart_hits) {
    }
    // Keep the controller/CPU enables, switching the UART device mask to RX.
    PRISM_UART->irq_enable = PRISM_UART_IRQ_ENABLE_RX_VALID_MASK;
    put_text("\r\nREADY_RX send R\r\n");
    while (!received_byte) {
    }
    if (received_byte != 'R' || timer_hits != 1 || gpio_hits != 1 || spi_hits != 1) {
        ++failures;
    }
    __asm__ volatile ("ecall");
    if (last_fault.mcause != ENVIRONMENT_CALL) {
        ++failures;
    }
    PRISM_UART->irq_enable = 0;
    put_text(failures ? "IRQ FAIL " : "IRQ PASS ");
    put_text("timer=");
    put_hex(timer_hits);
    put_text(" gpio=");
    put_hex(gpio_hits);
    put_text(" uart=");
    put_hex(uart_hits);
    put_text(" spi=");
    put_hex(spi_hits);
    put_text(" failures=");
    put_hex(failures);
    put_text("\r\n");
    result = failures ? 0xbad : 0x600d600d;
    // The application harness requires GPIO A 0x80 together with the UART PASS text.
    PRISM_GPIO_A->output = failures ? 0xee : 0x80;
    for (;;) {
        wfi();
    }
}
