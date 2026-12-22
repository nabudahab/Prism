# The resident ROM restarts this RAM application through its header and
# handles ECALL and EBREAK. Verify returned arguments and save each entry
# at signature byte 64 + 16 * entry, as in trap_test.inc.
.option norvc
.option norelax
.option arch, +zicsr
.section .text
.global main
main:
    la s0, trap_signature
    li a0, 0x12345678
    li a1, 0x23456789
    li a7, 0x76543210
c_ecall:
    ecall
    li t6, 7
    li t0, 0x12345678
    bne a0, t0, c_fail
    li t0, 0x23456789
    bne a1, t0, c_fail
    li t0, 0x76543210
    bne a7, t0, c_fail
    la t0, last_fault
    lw t1, 0(t0)
    sw t1, 64(s0)
    li t2, 11
    li t6, 1
    bne t1, t2, c_fail
    lw t1, 4(t0)
    sw t1, 68(s0)
    la t2, c_ecall
    li t6, 2
    bne t1, t2, c_fail
    lw t1, 8(t0)
    sw t1, 72(s0)
    li t6, 3
    bnez t1, c_fail
    lw t1, 12(t0)
    li t6, 11
    bnez t1, c_fail
c_ebreak:
    ebreak
    la t0, last_fault
    lw t1, 0(t0)
    sw t1, 80(s0)
    li t2, 3
    li t6, 1
    bne t1, t2, c_fail
    lw t1, 4(t0)
    sw t1, 84(s0)
    la t2, c_ebreak
    li t6, 2
    bne t1, t2, c_fail
    lw t1, 8(t0)
    sw t1, 88(s0)
    li t6, 3
    bnez t1, c_fail
    li t0, 2
    sw t0, 4(s0)
    li t0, 0x54524150
    sw t0, 0(s0)
    csrwi mie, 0
    wfi
c_fail:
    sw t6, 8(s0)
    li t0, 0xdead0000
    or t0, t0, t6
    sw t0, 0(s0)
    csrwi mie, 0
    wfi
.global expected_traps
.equ expected_traps, 2
.section .bss
.balign 8
.global trap_signature
trap_signature: .space 512
