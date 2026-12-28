#include "prism_memory_map.h"
#include "soc_bench_bindings.h"
#include "riscv.h"
#include "trap.h"
#include "prism_irq_handlers.h"

// Self-checking test for the system_tb application_interrupts cases: timer, GPIO,
// SPI and UART handlers called through the boot service. The GPIO input must
// loop back output bit 0; send R on UART after the READY_RX prompt.
#ifndef IRQ_TIMER_TICKS
#define IRQ_TIMER_TICKS 1000000u
#endif

// Expand the routed source number before joining it to the register field name.
#define PRIORITY_FIELD(bit) priority_##bit
#define IRQ_PRIORITY(bit) BENCH_IRQ_REGS->PRIORITY_FIELD(bit)

volatile uint32_t timer_hits;
volatile uint32_t gpio_hits;
volatile uint32_t uart_hits;
volatile uint32_t spi_hits;
volatile uint32_t received_byte;
volatile uint32_t failures;
volatile uint32_t result;

static void put_char(char value)
{
    while (!(BENCH_UART_REGS->status & PRISM_UART_STATUS_TX_READY_MASK)) {
    }
    BENCH_UART_REGS->tx = (uint8_t)value;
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
        high = BENCH_TIMER_REGS->mtime_high;
        low = BENCH_TIMER_REGS->mtime_low;
        check = BENCH_TIMER_REGS->mtime_high;
    } while (high != check);
    return ((uint64_t)high << 32) | low;
}
static void arm_timer(uint64_t deadline)
{
    // Keep the split compare update from transiently installing an early time.
    BENCH_TIMER_REGS->mtimecmp_low = UINT32_MAX;
    BENCH_TIMER_REGS->mtimecmp_high = (uint32_t)(deadline >> 32);
    BENCH_TIMER_REGS->mtimecmp_low = (uint32_t)deadline;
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
void BENCH_IRQ_SPI_HANDLER(void)
{
    // W1C COMPLETE consumes the receive-valid flag and drops the SPI IRQ level.
    BENCH_SPI_REGS->irq_pending = PRISM_SPI_IRQ_PENDING_COMPLETE_MASK;
    ++spi_hits;
}
void BENCH_IRQ_GPIO_A_HANDLER(void)
{
    if (spi_hits != 1) {
        ++failures; // SPI has higher priority.
    }
    // W1C the observed edge flags; the output latch may remain high afterward.
    BENCH_GPIO_A_REGS->irq_pending = BENCH_GPIO_A_REGS->irq_pending;
    ++gpio_hits;
}
void BENCH_IRQ_UART_HANDLER(void)
{
    uint32_t pending = BENCH_UART_REGS->irq_pending;
    // RX_VALID clears by consuming RX. The IRQ_PENDING W1C below clears the
    // sampled TX_COMPLETE/error flags; writing its RX_VALID bit has no effect.
    if (pending & PRISM_UART_IRQ_PENDING_RX_VALID_MASK) {
        received_byte = BENCH_UART_REGS->rx;
    }
    BENCH_UART_REGS->irq_pending = pending;
    ++uart_hits;
}

int main(void)
{
    csr_write(mcountinhibit, 0);
    // Divider is peripheral clocks per bit: 100 MHz / 115200 rounds to 868.
    // This clock assumption also applies when main is reached by a boot-service restart.
    BENCH_UART_REGS->divider = 868;
    // Set safe output values before enabling pads, then select/clear GPIO edges.
    BENCH_GPIO_A_REGS->output = 0;
    BENCH_GPIO_A_REGS->output_enable = 0xff;
    BENCH_GPIO_A_REGS->irq_rise = 1;
    BENCH_GPIO_A_REGS->irq_pending = 0xff;
    // Enable level 1: each device's IRQ_ENABLE gates its own pending events.
    // GPIO/SPI events accumulate here while controller/CPU entry stays masked.
    BENCH_GPIO_A_REGS->irq_enable = 1;
    BENCH_SPI_REGS->irq_enable = 1;
    BENCH_SPI_REGS->data = 0xa5;
    while (!(BENCH_SPI_REGS->status & PRISM_SPI_STATUS_RX_VALID_MASK)) {
    }
    BENCH_GPIO_A_REGS->set = 1; // board pad/simulation loopback generates the input edge
    while (!(BENCH_GPIO_A_REGS->irq_pending & 1)) {
    }
    // Give SPI higher priority so its callback runs before the GPIO callback.
    IRQ_PRIORITY(BENCH_IRQ_GPIO_A_BIT) = 1;
    IRQ_PRIORITY(BENCH_IRQ_SPI_BIT) = 12;
    // Enable level 2: ENABLE_SET sets the controller's ENABLE source masks.
    // The pending SPI source wins over GPIO because its priority is greater.
    BENCH_IRQ_REGS->enable_set = BENCH_IRQ_GPIO_A_MASK | BENCH_IRQ_SPI_MASK | BENCH_IRQ_UART_MASK;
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
    if (BENCH_IRQ_REGS->pending & BENCH_IRQ_SPI_MASK) {
        ++failures;
    }
    // Timer has its own machine cause: program mtimecmp, then enable mie.MTIE.
    arm_timer(time_now() + IRQ_TIMER_TICKS);
    csr_set(mie, UINT32_C(1) << IRQ_TIMER);
    while (!timer_hits) {
    }
    // Clear old TX/error flags before enabling TX_COMPLETE for this byte.
    // 14 = TX_COMPLETE | OVERRUN | FRAME_ERROR (IRQ_PENDING bits 1-3).
    BENCH_UART_REGS->irq_pending = 14;
    BENCH_UART_REGS->irq_enable = PRISM_UART_IRQ_ENABLE_TX_COMPLETE_MASK;
    put_char('U');
    while (!uart_hits) {
    }
    // Keep the controller/CPU enables, switching the UART device mask to RX.
    BENCH_UART_REGS->irq_enable = PRISM_UART_IRQ_ENABLE_RX_VALID_MASK;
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
    BENCH_UART_REGS->irq_enable = 0;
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
    BENCH_GPIO_A_REGS->output = failures ? 0xee : 0x80;
    for (;;) {
        wfi();
    }
}
