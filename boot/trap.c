#include "trap.h"
#include "riscv.h"
#include "prism_memory_map.h"
#include "image.h"

extern const app_image_t __app_start;
extern void (*const __external_irq_dispatch_ptr)(uint32_t claim_id);

// The build defines PRISM_BOOT_IRQ_BASE when the SoC installs an interrupt controller.
#ifdef PRISM_BOOT_IRQ_BASE
#define IRQ_CONTROLLER ((prism_irq_regs_t *)(uintptr_t)PRISM_BOOT_IRQ_BASE)
#endif

#ifdef __riscv_32e
#define IRQ_UPPER_CLOBBERS
#else
#define IRQ_UPPER_CLOBBERS "t3", "t4", "t5", "t6", "a6", "a7",
#endif

#define CALL_IRQ(slot)                                                      \
    __asm__ volatile (                                                     \
        "la t0, " #slot "\n"                                               \
        "lw t0, 0(t0)\n"                                                   \
        "jalr ra, 0(t0)"                                                   \
        ::: "ra", "t0", "t1", "t2", "a0", "a1", "a2", "a3", "a4", "a5",  \
            IRQ_UPPER_CLOBBERS "memory")

volatile fault_info_t last_fault;

void trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval, uint32_t mhartid)
{
    uint32_t cause = mcause & CAUSE_MASK;

    last_fault.mcause = mcause;
    last_fault.mepc = mepc;
    last_fault.mtval = mtval;
    last_fault.mhartid = mhartid;

    if (mcause & INTERRUPT_BIT) {
        // Dispatch only causes enabled in mie; any other interrupt cause returns.
        if (cause >= 32 || !(csr_read(mie) & (UINT32_C(1) << cause))) {
            return;
        }

        switch (cause) {
            case IRQ_TIMER:
                CALL_IRQ(__timer_irq_handler_ptr);
                break;

            case IRQ_SOFTWARE: {
#ifdef PRISM_BOOT_IRQ_BASE
                // The MMIO completion and fence acknowledge retained MSIP before
                // dispatch; the callback also services the direct software IRQ pin.
                IRQ_CONTROLLER->msip_clear = UINT32_C(1) << mhartid;
                fence();
#endif
                if (__app_start.magic == APP_MAGIC) {
                    CALL_IRQ(__software_irq_handler_ptr);
                }
                break;
            }

            case IRQ_EXTERNAL: {
#ifdef PRISM_BOOT_IRQ_BASE
                uint32_t claim_id = IRQ_CONTROLLER->current_irq;
                if (claim_id != 0) {
                    __external_irq_dispatch_ptr(claim_id);
                    // Publish device acknowledgments before releasing the claim.
                    fence();
                    IRQ_CONTROLLER->current_irq = claim_id;
                }
#else
                // The direct IRQ has no controller claim ID.
                __external_irq_dispatch_ptr(0);
#endif
                break;
            }

            case IRQ_WRITEBACK_ERROR:
                // The lost line belongs to no instruction, so record it and
                // resume. mtval holds the MWBERR value: line, OVERFLOW, VALID.
                last_fault.mtval = csr_read_clear(PRISM_CSR_MWBERR, MWBERR_VALID | MWBERR_OVERFLOW);
                break;

            default:
                break;
        }
    }
    else if (cause == BREAKPOINT || cause == ENVIRONMENT_CALL) {
        // Resume after the trapping instruction. Its first parcel's bits 1:0
        // are 11 only for a 32-bit encoding (ECALL, EBREAK); C.EBREAK is 16-bit.
        uint16_t parcel = *(volatile const uint16_t *)mepc;
        if ((parcel & 0x3u) == 0x3u) {
            csr_write(mepc, mepc + 4);
        }
        else {
            csr_write(mepc, mepc + 2);
        }
    }
    else {
        switch (cause) {
            case INSTRUCTION_MISALIGNED:
            case INSTRUCTION_ACCESS_FAULT:
            case ILLEGAL_INSTRUCTION:
            case LOAD_ACCESS_FAULT:
            case STORE_ACCESS_FAULT:
            case LOAD_MISALIGNED:
            case STORE_MISALIGNED:
                // Unrecoverable exception: stop here; last_fault holds the details.
                for (;;) {
                }

            default:
                break;
        }
    }
}
