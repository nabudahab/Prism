/* Interrupt controller driver for prism_irq_registers_v1
 * (docs/peripherals.md#interrupt-controller).
 *
 * Every function takes the controller's register pointer, such as PRISM_IRQ.
 * Sources are named by the generated PRISM_IRQ_<NAME>_MASK and _BIT macros.
 * The boot service claims and completes each external interrupt around the
 * device's <name>_irq_handler, so handlers never touch CURRENT_IRQ. */
#ifndef PRISM_IRQ_H
#define PRISM_IRQ_H
#include <stdint.h>
#include "prism_memory_map.h"
#include "riscv.h"

#ifdef __cplusplus
extern "C" {
#endif

#define PRISM_IRQ_MAX_PRIORITY 15u
#define PRISM_MIE_MEIE (UINT32_C(1) << 11)
#define PRISM_MSTATUS_MIE (UINT32_C(1) << 3)

/* Enable or disable the sources in mask; other sources keep their state. */
static inline void prism_irq_enable_sources(prism_irq_regs_t *irq, uint32_t mask)
{
    irq->enable_set = mask;
}

static inline void prism_irq_disable_sources(prism_irq_regs_t *irq, uint32_t mask)
{
    irq->enable_clear = mask;
}

/* Set source's priority, 0 to PRISM_IRQ_MAX_PRIORITY; the higher priority
 * wins and the lower source number breaks a tie. source is a _BIT value. */
static inline void prism_irq_set_priority(prism_irq_regs_t *irq, uint32_t source, uint32_t priority)
{
    volatile uint32_t *word = (volatile uint32_t *)((uintptr_t)irq + PRISM_IRQ_PRIORITY_0_OFFSET +
                                                    4u * source);
    *word = priority;
}

/* Sources whose devices request an interrupt, enabled or not. */
static inline uint32_t prism_irq_pending(prism_irq_regs_t *irq)
{
    return irq->pending;
}

/* Let machine external interrupts reach this hart and enable interrupts
 * globally. mie is per hart: call it only on the hart that services the
 * enabled sources. */
static inline void prism_irq_enable_cpu(void)
{
    csr_set(mie, PRISM_MIE_MEIE);
    csr_set(mstatus, PRISM_MSTATUS_MIE);
}

#ifdef __cplusplus
}
#endif
#endif
