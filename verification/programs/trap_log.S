// Test trap_handler for boot/trap_entry.S. The fixture supplies a test_trap_acknowledge
// function taking mcause and returning a claim ID, or zero when there is no claim.
// The single hart logs {mcause, mepc, claim ID} and publishes the count last.
.equ TRAP_LOG_CAPACITY, 64
.equ TRAP_LOG_RECORD_BYTES, 12

.section .text
.balign 4
.global trap_handler
trap_handler:
    addi sp, sp, -16
    sw ra, 0(sp)
    sw a0, 4(sp)
    sw a1, 8(sp)
    call test_trap_acknowledge

    la t0, trap_log
    lw t1, 0(t0)
    // Count extra entries even if a repeatedly asserted source fills the log.
    li t2, TRAP_LOG_CAPACITY
    bgeu t1, t2, .Ltrap_log_publish_count

    // Scale by three words without requiring the M extension.
    slli t2, t1, 1
    add t2, t2, t1
    slli t2, t2, 2
    add t2, t2, t0
    lw a1, 4(sp)
    sw a1, 4(t2)
    lw a1, 8(sp)
    sw a1, 8(t2)
    sw a0, 12(t2)

.Ltrap_log_publish_count:
    addi t1, t1, 1
    sw t1, 0(t0)
    lw ra, 0(sp)
    addi sp, sp, 16
    ret

.section .bss
.balign 4
.global trap_log
trap_log:
    .zero 4 + TRAP_LOG_CAPACITY * TRAP_LOG_RECORD_BYTES
