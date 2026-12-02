// GPIO A output bits 7:1 mark the phase for the bench. Both banks use input
// bit 0 for stimulus. The foreground waits for the phase's trap count.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=interrupt_schedule_lat2_seed1
.equ MSTATUS_MIE, 1 << 3
.equ MSIP_MASK, 1 << 3
.equ MTIP_MASK, 1 << 7
.equ MEIP_MASK, 1 << 11
.equ MACHINE_INTERRUPTS, MEIP_MASK | MSIP_MASK | MTIP_MASK
.equ MACHINE_SOFTWARE, 0x80000003
.equ MACHINE_TIMER, 0x80000007
.equ MACHINE_EXTERNAL, 0x8000000b
.equ GPIO_IRQ_MASK, GPIO_A_IRQ_MASK | GPIO_B_IRQ_MASK
.if GPIO_A_IRQ_BIT > GPIO_B_IRQ_BIT
    .equ HIGHER_GPIO_BIT, GPIO_A_IRQ_BIT
.else
    .equ HIGHER_GPIO_BIT, GPIO_B_IRQ_BIT
.endif
.equ HIGHER_GPIO_PRIORITY, PRISM_IRQ_PRIORITY_0_OFFSET + 4 * HIGHER_GPIO_BIT
.equ FIRST_PAIR_TRAPS, 4
.equ OVERLAP_TRAPS, 6
.equ FIRST_SINGLE_PHASE, 3
.equ SINGLE_EVENTS, 48
.equ LAST_SINGLE_PHASE, FIRST_SINGLE_PHASE + SINGLE_EVENTS - 1
.equ LAST_TRAP_COUNT, OVERLAP_TRAPS + SINGLE_EVENTS

    la sp, __stack_top
    la t0, trap_entry
    csrw mtvec, t0
    la s3, trap_log
    la s6, work_words
    li s0, GPIO_A_BASE
    li s1, GPIO_B_BASE
    li s2, IRQ_BASE
    li s9, TIMER_BASE
    li t0, -1
    sw t0, PRISM_TIMER_MTIMECMP_HIGH_OFFSET(s9)

    // Either transition on pin 0 generates one pending edge. Higher GPIO A
    // bits drive the phase signal while bit 0 remains an input.
    li t0, 1
    sw t0, PRISM_GPIO_IRQ_RISE_OFFSET(s0)
    sw t0, PRISM_GPIO_IRQ_FALL_OFFSET(s0)
    sw t0, PRISM_GPIO_IRQ_ENABLE_OFFSET(s0)
    sw t0, PRISM_GPIO_IRQ_RISE_OFFSET(s1)
    sw t0, PRISM_GPIO_IRQ_FALL_OFFSET(s1)
    sw t0, PRISM_GPIO_IRQ_ENABLE_OFFSET(s1)
    li t1, 0xfe
    sw t1, PRISM_GPIO_OUTPUT_ENABLE_OFFSET(s0)
    li s10, GPIO_IRQ_MASK
    sw s10, PRISM_IRQ_ENABLE_SET_OFFSET(s2)

    // Phase 1 gives the higher-numbered source priority over the lower
    // source's reset priority of 1. Set MSIP and a timer deadline while
    // global interrupts are masked.
    li t1, 2
    sw t1, HIGHER_GPIO_PRIORITY(s2)
    sw t0, PRISM_IRQ_MSIP_SET_OFFSET(s2)
    lw t2, PRISM_TIMER_MTIME_LOW_OFFSET(s9)
    addi t2, t2, 200 // Peripheral clocks until MTIP becomes pending.
    sw t2, PRISM_TIMER_MTIMECMP_LOW_OFFSET(s9)
    sw zero, PRISM_TIMER_MTIMECMP_HIGH_OFFSET(s9)
    li s8, MACHINE_INTERRUPTS
    csrw mie, s8
    li s4, 1
    li s5, FIRST_PAIR_TRAPS
    call wait_for_pair

    // Phase 2 gives the two GPIO banks the same priority.
    csrci mstatus, MSTATUS_MIE
    li t0, 1
    sw t0, HIGHER_GPIO_PRIORITY(s2)
    li s8, MEIP_MASK
    li s4, 2
    li s5, OVERLAP_TRAPS
    call wait_for_pair

    li s4, FIRST_SINGLE_PHASE
next_single:
    slli t0, s4, 1
    sw t0, PRISM_GPIO_OUTPUT_OFFSET(s0)
    addi s5, s5, 1
    call foreground
    addi s4, s4, 1
    li t1, LAST_SINGLE_PHASE
    bleu s4, t1, next_single

    // Leave interrupt delivery enabled for a quiet period after the last edge.
    li s5, LAST_TRAP_COUNT
    li s7, 32
    call foreground_loop
    csrwi mie, 0
    wfi

wait_for_pair:
    slli t0, s4, 1
    sw t0, PRISM_GPIO_OUTPUT_OFFSET(s0)
wait_for_pending:
    lw t0, PRISM_IRQ_PENDING_OFFSET(s2)
    and t0, t0, s10
    bne t0, s10, wait_for_pending
    csrr t0, mip
    and t0, t0, s8
    bne t0, s8, wait_for_pending
    csrsi mstatus, MSTATUS_MIE

foreground:
    li s7, 0
foreground_loop:
    lw t0, 0(s6)
    addi t0, t0, 1
    sw t0, 0(s6)
    li t1, 3
#ifdef __riscv_mul
    mul t2, t0, t1
#else
    add t2, t0, t1
#endif
#ifdef __riscv_div
    divu t3, t2, t1
#else
    xor t3, t2, t1
#endif
    csrrw t4, mscratch, t3
    xor t3, t3, t4
    sw t3, 4(s6)
    lw t3, 0(s3)
    bltu t3, s5, foreground_loop
    addi s7, s7, -1
    bgez s7, foreground_loop
    ret

test_trap_acknowledge:
    li t0, MACHINE_EXTERNAL
    beq a0, t0, acknowledge_external
    li t0, MACHINE_SOFTWARE
    beq a0, t0, acknowledge_software
    li t0, MACHINE_TIMER
    beq a0, t0, acknowledge_timer
    li a0, 0
    ret

acknowledge_external:
    li t0, IRQ_BASE
    lw a0, PRISM_IRQ_CURRENT_IRQ_OFFSET(t0)
    li t1, GPIO_A_IRQ_CLAIM_ID
    li t2, GPIO_A_BASE
    beq a0, t1, clear_gpio
    li t1, GPIO_B_IRQ_CLAIM_ID
    li t2, GPIO_B_BASE
    bne a0, t1, unknown_external
clear_gpio:
    li t1, 1
    sw t1, PRISM_GPIO_IRQ_PENDING_OFFSET(t2)
    fence iorw, iorw
    sw a0, PRISM_IRQ_CURRENT_IRQ_OFFSET(t0)
unknown_external:
    ret

acknowledge_software:
    li t0, IRQ_BASE
    li t1, 1
    sw t1, PRISM_IRQ_MSIP_CLEAR_OFFSET(t0)
    li a0, 0
    ret

acknowledge_timer:
    li t0, TIMER_BASE
    li t1, -1
    sw t1, PRISM_TIMER_MTIMECMP_LOW_OFFSET(t0)
    sw t1, PRISM_TIMER_MTIMECMP_HIGH_OFFSET(t0)
    li a0, 0
    ret

#include "../../boot/trap_entry.S"
#include "trap_log.S"

.section .bss
.balign 4
work_words:
    .zero 8
