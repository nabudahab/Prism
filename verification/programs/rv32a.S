// Flat-memory A-extension program for Spike comparison at the core and tile
// boundaries. It uses x0-x15 only, so it also runs under E. Data starts at
// RAM offset 0x1000; misaligned atomics trap to a handler that resumes after them.
    la t0, handler
    csrw mtvec, t0
    li s0, PRISM_RAM_BASE + 0x1000
    li s1, PRISM_RAM_BASE + 0x1004

// LR/SC with a consumed reservation, a second LR and a local store.
// The adjacent word belongs to the same reservation when it spans at least 8 bytes.
    li t1, 5
    sw t1, 0(s0)
    lr.w a0, (s0)
    addi a0, a0, 1
    sc.w a1, a0, (s0)
    sc.w a2, a0, (s0)
    lr.w a3, (s0)
    sc.w a4, a3, (s1)
    sc.w a4, a3, (s0)
    lr.w a5, (s0)
    sw t1, 0(s0)
    sc.w a5, a0, (s0)
    lr.w t2, (s0)
    lr.w t2, (s1)
    sc.w a1, t1, (s0)
    sc.w a1, t1, (s1)

// Each AMO with signed and unsigned extremes; rd = x0 still writes memory.
    li t1, 0x7fffffff
    li t2, -1
    amoswap.w a0, t1, (s0)
    amoadd.w a1, t2, (s0)
    amoxor.w a2, t2, (s0)
    amoand.w a3, t1, (s0)
    amoor.w a4, t2, (s0)
    amomin.w a5, t1, (s0)
    amomax.w a0, t1, (s0)
    amominu.w a1, t2, (s0)
    amomaxu.w a2, t2, (s0)
    li t1, 0x80000000
    amomin.w a3, t1, (s0)
    amomaxu.w a4, zero, (s0)
    amoadd.w zero, t2, (s1)
    amoswap.w s1, s1, (s1)

// An LR/SC loop increments a counter; the reservation survives the loop body.
    li s1, PRISM_RAM_BASE + 0x1004
    li a5, 8
1:
    lr.w a0, (s1)
    addi a0, a0, 3
    sc.w a1, a0, (s1)
    bnez a1, 1b
    addi a5, a5, -1
    bnez a5, 1b

// Misaligned atomics trap before any access; the handler counts them.
    li t0, 0
    addi a0, s0, 2
    lr.w a1, (a0)
    sc.w a1, a1, (a0)
    amoadd.w a1, a1, (a0)
    sw t0, 8(s0)

    csrwi mie, 0
    wfi

handler:
    csrr a2, mepc
    addi a2, a2, 4
    csrw mepc, a2
    addi t0, t0, 1
    mret
