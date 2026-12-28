#include "prism_memory_map.h"
#include "soc_bench_bindings.h"
#include "riscv.h"
#include "trap.h"

// Self-checking timer wake test for the system_tb application_wfi case. Four
// wakes alternate immediate trap entry from WFI with waking while global MIE
// is clear, then enabling MIE to service the pending timer interrupt.
#ifndef TIMER_INTERVAL_TICKS
#define TIMER_INTERVAL_TICKS 5000000u
#endif

volatile uint32_t ticks;
volatile uint32_t phase;
volatile uint32_t failures;
extern const char wfi_resume_pc[];

/* Executes WFI and returns. wfi_resume_pc labels the instruction after WFI, so
 * a timer interrupt taken at WFI must report it as mepc.
 */
__attribute__((naked,noinline)) static void wait_once(void)
{
    __asm__ volatile ("wfi\n.global wfi_resume_pc\nwfi_resume_pc:\nret");
}
static uint64_t time_now(void)
{
    // Retry across rollover: the timer has independently readable RV32 halves.
    uint32_t hi;
    uint32_t lo;
    uint32_t check;
    do {
        hi = BENCH_TIMER_REGS->mtime_high;
        lo = BENCH_TIMER_REGS->mtime_low;
        check = BENCH_TIMER_REGS->mtime_high;
    } while (hi != check);
    return ((uint64_t)hi << 32) | lo;
}
static void arm_timer(uint64_t deadline)
{
    // Avoid an early deadline between the two RV32 compare-word stores.
    BENCH_TIMER_REGS->mtimecmp_low = UINT32_MAX;
    BENCH_TIMER_REGS->mtimecmp_high = (uint32_t)(deadline >> 32);
    BENCH_TIMER_REGS->mtimecmp_low = (uint32_t)deadline;
}
void timer_irq_handler(void)
{
    ++ticks;
    if ((phase & 1u) && csr_read(mepc) != (uintptr_t)wfi_resume_pc) {
        ++failures;
    }
    // Moving mtimecmp beyond mtime acknowledges the level before ROM returns.
    // After four wakes, leave the deadline at the maximum counter value.
    arm_timer(ticks < 4 ? time_now() + TIMER_INTERVAL_TICKS : UINT64_MAX);
}
static void put_text(const char *text)
{
    while (*text) {
        while (!(BENCH_UART_REGS->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        }
        BENCH_UART_REGS->tx = (uint8_t)*text++;
    }
}
int main(void)
{
    csr_write(mcountinhibit, 0);
    BENCH_UART_REGS->divider = 868; // 100 MHz peripheral clock / 115200 baud, rounded
    put_text("WFI TEST: four timer wakes, alternating global MIE\r\n");
    phase = 1;
    // The timer uses the machine timer cause, bypassing device/controller enables.
    // Set a future deadline before enabling MTIE and global mstatus.MIE.
    arm_timer(time_now() + TIMER_INTERVAL_TICKS);
    csr_set(mie, 1u << IRQ_TIMER);
    csr_set(mstatus, 8);
    for (uint32_t expected = 1; expected <= 4; ++expected) {
        phase = expected;
        if (expected & 1u) {
            wait_once();
        }
        else {
            // Disable global entry before checking the condition, so an IRQ
            // cannot be handled between that check and WFI and lose the wake.
            csr_clear(mstatus, 8);
            if (ticks < expected) {
                wait_once();
            }
            if (!(csr_read(mip) & (1u << IRQ_TIMER))) {
                ++failures;
            }
            csr_set(mstatus, 8);
        }
        while (ticks < expected) {
            nop(); // allow the re-enabled IRQ to enter
        }
        if (ticks != expected) {
            ++failures;
        }
        put_text(expected & 1u ? "WFI wake: trap and exact resume\r\n" :
                                "WFI wake: global MIE=0, then handler\r\n");
    }
    if (ticks != 4 || last_fault.mcause != (INTERRUPT_BIT | IRQ_TIMER)) {
        ++failures;
    }
    put_text(failures ? "WFI FAIL\r\n" : "WFI PASS ticks=4 irq=4 failures=0\r\n");
    for (;;) {
        wfi();
    }
}
