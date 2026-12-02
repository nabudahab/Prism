#ifndef RISCV_H
#define RISCV_H

/* GNU C/C++ helpers for standard RISC-V instructions; no SoC addresses.
 * Callers must select a matching ISA, privilege mode and implemented CSRs.
 * CSR operands are assembler names or literal numbers, never runtime values.
 * CSR macros, WFI and fence helpers include a compiler memory clobber to keep
 * C memory accesses on their respective sides of the operation. The explicit
 * fence helpers also emit hardware memory fences.
 */
#include <stdint.h>
#if !defined(__riscv) || (__riscv_xlen != 32 && __riscv_xlen != 64)
#error "riscv.h requires an RV32 or RV64 compiler"
#endif
#define RISCV_STRINGIFY_(value) #value
#define RISCV_STRINGIFY(value) RISCV_STRINGIFY_(value)

#define csr_read(csr) __extension__ ({ \
    unsigned long _riscv_result; \
    __asm__ volatile ("csrr %0, " RISCV_STRINGIFY(csr) \
                      : "=r"(_riscv_result) :: "memory"); \
    _riscv_result; \
})
#define csr_write(csr, value) do { \
    unsigned long _riscv_value = (unsigned long)(value); \
    __asm__ volatile ("csrw " RISCV_STRINGIFY(csr) ", %0" \
                      :: "r"(_riscv_value) : "memory"); \
} while (0)
#define csr_swap(csr, value) __extension__ ({ \
    unsigned long _riscv_value = (unsigned long)(value), _riscv_result; \
    __asm__ volatile ("csrrw %0, " RISCV_STRINGIFY(csr) ", %1" \
                      : "=r"(_riscv_result) : "r"(_riscv_value) : "memory"); \
    _riscv_result; \
})
#define csr_set(csr, mask) do { \
    unsigned long _riscv_mask = (unsigned long)(mask); \
    __asm__ volatile ("csrs " RISCV_STRINGIFY(csr) ", %0" \
                      :: "r"(_riscv_mask) : "memory"); \
} while (0)
#define csr_clear(csr, mask) do { \
    unsigned long _riscv_mask = (unsigned long)(mask); \
    __asm__ volatile ("csrc " RISCV_STRINGIFY(csr) ", %0" \
                      :: "r"(_riscv_mask) : "memory"); \
} while (0)
/* Returns the old value and clears mask bits in one instruction. */
#define csr_read_clear(csr, mask) __extension__ ({ \
    unsigned long _riscv_mask = (unsigned long)(mask), _riscv_result; \
    __asm__ volatile ("csrrc %0, " RISCV_STRINGIFY(csr) ", %1" \
                      : "=r"(_riscv_result) : "r"(_riscv_mask) : "memory"); \
    _riscv_result; \
})

/* Low 32 bits of the machine counters. Unsigned subtraction measures intervals
 * shorter than 2^32 counts, including an interval that crosses the wrap.
 * Reading never enables a counter or changes mcountinhibit. These are machine
 * CSR reads, not user-mode cycle/instret reads and not a wall-clock timebase.
 */
static inline uint32_t cycles(void)
{
    return (uint32_t)csr_read(mcycle);
}
static inline uint32_t instret(void)
{
    return (uint32_t)csr_read(minstret);
}

/* RV32 requires implemented high halves and a stable high/low/high sample.
 * Concurrent software writes to a counter require external serialization.
 */
static inline uint64_t cycles64(void)
{
#if __riscv_xlen == 32
    uint32_t high;
    uint32_t low;
    uint32_t check;
    do {
        high = (uint32_t)csr_read(mcycleh);
        low = cycles();
        check = (uint32_t)csr_read(mcycleh);
    } while (high != check);
    return ((uint64_t)high << 32) | low;
#else
    return (uint64_t)csr_read(mcycle);
#endif
}
static inline uint64_t instret64(void)
{
#if __riscv_xlen == 32
    uint32_t high;
    uint32_t low;
    uint32_t check;
    do {
        high = (uint32_t)csr_read(minstreth);
        low = instret();
        check = (uint32_t)csr_read(minstreth);
    } while (high != check);
    return ((uint64_t)high << 32) | low;
#else
    return (uint64_t)csr_read(minstret);
#endif
}
/* Prism write-back error record, implemented by Base and Singlecycle. On
 * Hazard3 any access to CSR 0x7c0 raises an illegal-instruction exception.
 * A failed D-cache write-back drops its line, records it here and raises
 * machine interrupt IRQ_WRITEBACK_ERROR (mie/mip bit 16). Read and clear it
 * together with csr_read_clear(PRISM_CSR_MWBERR, MWBERR_VALID |
 * MWBERR_OVERFLOW). See docs/memory.md.
 */
#define PRISM_CSR_MWBERR 0x7c0
#define MWBERR_VALID UINT32_C(0x00000001)    /* a lost line is recorded */
#define MWBERR_OVERFLOW UINT32_C(0x00000002) /* more lines lost while VALID */
#define MWBERR_LINE UINT32_C(0xfffffffc)     /* first lost line's address */
#define MIE_WRITEBACK_ERROR (UINT32_C(1) << 16)

static inline void nop(void)
{
    __asm__ volatile ("nop");
}
/* Privileged WFI availability and wake-up behavior depend on the core. */
static inline void wfi(void)
{
    __asm__ volatile ("wfi" ::: "memory");
}
static inline void fence(void)
{
    __asm__ volatile ("fence iorw, iorw" ::: "memory");
}
/* Requires Zifencei; only synchronizes this hart's instruction fetch. */
static inline void fence_i(void)
{
    __asm__ volatile ("fence.i" ::: "memory");
}
#endif
