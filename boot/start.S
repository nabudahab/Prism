#include "image.h"
// Hart 0 owns the boot service. Each hart uses its reserved stack. Reset
// waits for an upload; boot_restart tries the retained application header.
.option norvc
.option norelax
.section .text.start
.global _start, boot_restart

_start:
    li a0, 0
    j boot_initialize

// System restart enters at ROM + 0x40.
.org 0x40
boot_restart:
    li a0, 1

boot_initialize:
    // Each hart installs its trap context before enabling a wakeup source.
    csrwi mstatus, 0
    csrwi mie, 0
    csrr t0, mhartid
    mv s0, a0

    // linker.ld reserves the top of RAM for diagnostics and a downward stack.
    // This ROM vector also handles traps from the application.
    la t2, __stack_top
    la t1, __hart_stack_bytes
boot_stack:
    beqz t0, boot_vector
    sub t2, t2, t1
    addi t0, t0, -1
    j boot_stack
boot_vector:
    mv sp, t2
    la t1, trap_entry
    csrw mtvec, t1
    csrr t0, mhartid
    bnez t0, boot_secondary
    csrwi mcountinhibit, 0       // UART timeouts use the cycle counter.

    // Clear resident diagnostics before either upload or retained-image entry.
    la t0, __bss_start
    la t1, __bss_end
boot_clear_bss:
    bgeu t0, t1, boot_load
    sw zero, 0(t0)
    addi t0, t0, 4
    j boot_clear_bss

boot_load:
    mv a0, s0
    call loader_main
boot_park:
    wfi
    j boot_park

boot_secondary:
    csrwi mie, 8                // MSIE is bit 3.
    csrsi mstatus, 8            // MIE is bit 3.
    j boot_park

.section .text
.global boot_enter_application
boot_enter_application:
    // The loader validates these image.h offsets and fences uploaded code.
    // Clear application BSS on both upload and restart. The SDK entry restores
    // initialized data before main inherits disabled interrupts and mtvec.
    la t0, __app_start
    la t1, __stack_top
    mv sp, t1
    lw t1, APP_BSS_START(t0)
    lw t2, APP_BSS_END(t0)
app_clear_bss:
    bgeu t1, t2, app_run
    sw zero, 0(t1)
    addi t1, t1, 4
    j app_clear_bss
app_run:
    lw t0, APP_MAIN(t0)
    la ra, boot_park             // Park if main returns.
    jalr zero, 0(t0)

#include "trap_entry.S"
