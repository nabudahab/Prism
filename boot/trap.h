#ifndef PRISM_TRAP_H
#define PRISM_TRAP_H
#include <stdint.h>
#include "trap_causes.h"
#include "prism_memory_map.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint32_t mcause, mepc, mtval, mhartid;
} fault_info_t;

/* Shared trap diagnostics; quiesce trap writers before reading the full record.
 * For IRQ_WRITEBACK_ERROR, trap_handler stores the
 * cleared MWBERR value (lost line, OVERFLOW, VALID) in mtval and resumes. */
extern volatile fault_info_t last_fault;
void trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval, uint32_t mhartid);

/* Define these callbacks to replace the runtime defaults. The generated
 * prism_irq_handlers.h declares a callback for each routed external source.
 * The application dispatcher calls external_irq_handler for a claim without
 * a named definition or for a direct external IRQ. Check device pending
 * registers in that callback. Acknowledge the source before returning so the boot service
 * can fence the device writes and complete the claim.
 *
 * Handlers run inside trap_handler with mstatus.MIE clear. They must leave MIE
 * clear, must not trap, and must preserve mepc and the MPIE/MPP fields of
 * mstatus: trap_entry.S does not save them, and mret uses them. */
void timer_irq_handler(void);
/* Runs on the woken hart's stack with MIE clear after the boot service acknowledges any
 * installed MSIP bit. A secondary parks again on return. A wake set during the
 * handler traps again after mret. Publish shared arguments before waking the hart;
 * repeated sets while MSIP is already pending coalesce into one wake. A direct
 * software IRQ source stays asserted until the callback services that source. */
void software_irq_handler(void);
#ifdef PRISM_RUNTIME_MSIP_SET
/* hart must be smaller than PRISM_HART_COUNT. The fence publishes the caller's
 * shared mailbox before the interrupt-controller write. */
static inline void prism_wake_hart(uint32_t hart)
{
    __asm__ volatile ("fence iorw, iorw" ::: "memory");
    PRISM_RUNTIME_MSIP_SET = UINT32_C(1) << hart;
}
#endif
void external_irq_handler(void);
#ifdef __cplusplus
}
#endif
#endif
