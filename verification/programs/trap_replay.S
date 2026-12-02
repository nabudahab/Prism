// Exercise synchronous trap entry, a software interrupt and MMIO replay.
// Run: make sim configs/base.toml BENCH=system_tb CASE=trap_replay
.equ MSIP, 28
.equ MSIP_SET, 32
.equ MSIP_CLEAR, 36
.equ MACHINE_SOFTWARE_ENABLE, 8
.equ GLOBAL_INTERRUPT_ENABLE, 8
.equ MACHINE_ECALL, 11
.equ MACHINE_SOFTWARE_INTERRUPT, 0x80000003

    la t0, handler
    csrw mtvec, t0
    li s0, 0
    li s1, 0
    rdcycle a0
    ecall
    rdcycle a1
    csrr a2, minstret
    la t0, samples
    sw a0, 0(t0)
    sw a1, 4(t0)
    sw a2, 8(t0)
    li t0, 1
    bne s0, t0, fail

    li t0, TRAP_IRQ_BASE
    li t1, 1
    sw t1, MSIP_SET(t0)
    lw t2, MSIP(t0)
    bne t2, t1, fail
    csrr t2, mip
    andi t2, t2, MACHINE_SOFTWARE_ENABLE
    csrw mie, t2
    csrsi mstatus, GLOBAL_INTERRUPT_ENABLE
wait_for_irq:
    beqz s1, wait_for_irq
    bne s1, t1, fail
    csrwi mie, 0
    wfi

.balign 4
handler:
    csrr a3, mcause
    li a4, MACHINE_ECALL
    beq a3, a4, synchronous
    li a4, MACHINE_SOFTWARE_INTERRUPT
    bne a3, a4, fail
    sw t1, MSIP_CLEAR(t0)
    csrci mie, MACHINE_SOFTWARE_ENABLE
    addi s1, s1, 1
    mret
synchronous:
    csrr a3, mepc
    addi a3, a3, 4
    csrw mepc, a3
    addi s0, s0, 1
    mret
fail:
    j fail

.section .bss
.balign 4
samples:
    .space 12
