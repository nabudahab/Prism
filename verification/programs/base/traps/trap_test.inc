# Base architectural trap tests. s0-s6 and t0-t6 belong to the test handler.
.option norvc
.option norelax
.option arch, +zicsr, +a
.macro test_begin
#ifdef PRISM_TRAP_RAW
# The raw-program wrapper places _start at the top of .text, just above this code.
.section .text
#else
.section .text.start
.global _start
_start:
#endif
    la sp, __stack_top
    la s0, trap_signature
    li s1, 0
    li s6, 0
    la t0, trap_handler
    csrw mtvec, t0
    li t0, 8
    csrw mstatus, t0
    li a0, 0x5a5a1234
.endm
# Set s4 to the expected mtval before arming. Handler returns to resume exactly.
.macro expect_trap cause, fault_pc, resume
    li s2, \cause
    la s3, \fault_pc
    la s5, \resume
    li s6, 1
.endm
.macro check_sentinel
    li t0, 0x5a5a1234
    li t6, 7
    bne a0, t0, trap_fail
.endm
.macro check_poison
    lw t0, 24(s0)
    li t6, 8
    bnez t0, trap_fail
.endm
.macro test_end count
    li t6, 6
    bnez s6, trap_fail
    li t0, \count
    bne s1, t0, trap_fail
    csrr t0, mstatus
    andi t0, t0, 0x88
.if \count
    li t1, 0x88
.else
    li t1, 8
.endif
    li t6, 4
    bne t0, t1, trap_fail
    sw s1, 4(s0)
    li t0, 0x54524150
    sw t0, 0(s0)
    csrwi mie, 0
    wfi

.balign 4
trap_handler:
    csrr t0, mcause
    csrr t1, mepc
#if defined(PRISM_TRAP_RAW) && defined(TEST_BREAKPOINT)
    # Breakpoint mtval may be zero or the faulting PC.
    li t2, 0
#else
    csrr t2, mtval
#endif
    csrr t3, mstatus
    sw t0, 12(s0)
    sw t1, 16(s0)
    sw t2, 20(s0)
    li t6, 5
    beqz s6, trap_fail
    li t6, 1
    bne t0, s2, trap_fail
    li t6, 2
    bne t1, s3, trap_fail
    li t6, 3
    bne t2, s4, trap_fail
    andi t4, t3, 0x88
    li t5, 0x80
    li t6, 4
    bne t4, t5, trap_fail
    slli t4, s1, 4
    add t4, s0, t4
    sw t0, 64(t4)
    sw t1, 68(t4)
    sw t2, 72(t4)
    sw t3, 76(t4)
    addi s1, s1, 1
    li s6, 0
    csrw mepc, s5
    mret
trap_fail:
    sw t6, 8(s0)
    sw s1, 4(s0)
    li t0, 0xdead0000
    or t0, t0, t6
    sw t0, 0(s0)
    csrwi mie, 0
    wfi
.global expected_traps
.equ expected_traps, \count
.section .bss
.balign 8
.global trap_signature
trap_signature:
    .space 512
.section .text
.endm
