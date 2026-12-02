/* Generated from source/contracts/trap_causes.toml; edit that file, then run python3 scripts/build/trap_defs.py. */
#ifndef PRISM_TRAP_CAUSES_H
#define PRISM_TRAP_CAUSES_H
#include <stdint.h>
#define INTERRUPT_BIT UINT32_C(0x80000000)
#define CAUSE_MASK UINT32_C(0x7fffffff)

/* Synchronous exception encodings; definitions do not implement trap delivery. */
#define INSTRUCTION_MISALIGNED UINT32_C(0x00000000)
#define ILLEGAL_INSTRUCTION UINT32_C(0x00000002)
#define BREAKPOINT UINT32_C(0x00000003)
#define LOAD_MISALIGNED UINT32_C(0x00000004)
#define STORE_MISALIGNED UINT32_C(0x00000006)
#define ENVIRONMENT_CALL UINT32_C(0x0000000b)

/* Access-fault encodings; instruction/data error propagation differs by core. */
#define INSTRUCTION_ACCESS_FAULT UINT32_C(0x00000001)
#define LOAD_ACCESS_FAULT UINT32_C(0x00000005)
#define STORE_ACCESS_FAULT UINT32_C(0x00000007)

/* Machine interrupt codes: combine with INTERRUPT_BIT; source routing is separate. */
#define IRQ_SOFTWARE UINT32_C(0x00000003)
#define IRQ_TIMER UINT32_C(0x00000007)
#define IRQ_EXTERNAL UINT32_C(0x0000000b)
#define IRQ_WRITEBACK_ERROR UINT32_C(0x00000010)
#endif
