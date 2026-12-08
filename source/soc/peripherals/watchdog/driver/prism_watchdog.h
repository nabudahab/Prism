/* Watchdog driver for prism_watchdog32_registers_v1 (docs/watchdog.md).
 *
 * Every function takes the watchdog's register pointer, such as
 * PRISM_WATCHDOG. Counts are peripheral clocks. TIMEOUT and PRETIMEOUT accept
 * writes only while the countdown is stopped, so prism_watchdog_start stops
 * it first. */
#ifndef PRISM_WATCHDOG_H
#define PRISM_WATCHDOG_H
#include <stdbool.h>
#include <stdint.h>
#include "prism_memory_map.h"

#ifdef __cplusplus
extern "C" {
#endif

/* The only value FEED accepts. */
#define PRISM_WATCHDOG_FEED_KEY UINT32_C(0x51f15eed)
#define PRISM_WATCHDOG_EVENTS (PRISM_WATCHDOG_IRQ_PENDING_PRETIMEOUT_MASK | \
                               PRISM_WATCHDOG_IRQ_PENDING_EXPIRY_MASK)

/* Start a countdown of timeout clocks (nonzero). pretimeout is the COUNT
 * value that raises the warning event; it must be below timeout, and 0
 * disables the warning. With reset set, expiry resets the SoC; otherwise
 * expiry only stops the countdown and records the EXPIRY event. Clears old
 * events first. */
static inline void prism_watchdog_start(prism_watchdog_regs_t *watchdog, uint32_t timeout,
                                        uint32_t pretimeout, bool reset)
{
    /* EXPIRED rejects an ENABLE that sets RESET_ENABLE; only an interrupt-only
     * rearm clears it, so rearm that way before stopping. */
    if (watchdog->status & PRISM_WATCHDOG_STATUS_EXPIRED_MASK) {
        watchdog->control = PRISM_WATCHDOG_CONTROL_ENABLE_MASK;
    }
    watchdog->control = 0;
    watchdog->timeout = timeout;
    watchdog->pretimeout = pretimeout;
    watchdog->irq_pending = PRISM_WATCHDOG_EVENTS;
    watchdog->control = PRISM_WATCHDOG_CONTROL_ENABLE_MASK |
        (reset ? PRISM_WATCHDOG_CONTROL_RESET_ENABLE_MASK : 0u);
}

static inline void prism_watchdog_stop(prism_watchdog_regs_t *watchdog)
{
    watchdog->control = 0;
}

/* Reload COUNT from TIMEOUT. Valid while the countdown runs, and after an
 * interrupt-only expiry, which it rearms; otherwise the write returns a bus
 * error. */
static inline void prism_watchdog_feed(prism_watchdog_regs_t *watchdog)
{
    watchdog->feed = PRISM_WATCHDOG_FEED_KEY;
}

/* Return whether the last reset came from the watchdog, and clear the record.
 * Call it early in main, before anything can request another reset. */
static inline bool prism_watchdog_take_reset_cause(prism_watchdog_regs_t *watchdog)
{
    bool watchdog_reset = (watchdog->reset_cause & PRISM_WATCHDOG_RESET_CAUSE_WATCHDOG_MASK) != 0;
    if (watchdog_reset) {
        watchdog->reset_cause = PRISM_WATCHDOG_RESET_CAUSE_WATCHDOG_MASK;
    }
    return watchdog_reset;
}

#ifdef PRISM_WATCHDOG_EXEMPT_WORD
/* Keep the device with exempt bit bit, a PRISM_WATCHDOG_EXEMPT_<NAME> value,
 * through a watchdog reset. Read-modify-write: one hart configures EXEMPT. */
static inline void prism_watchdog_exempt(prism_watchdog_regs_t *watchdog, uint32_t bit)
{
    watchdog->exempt[PRISM_WATCHDOG_EXEMPT_WORD(bit)] |= PRISM_WATCHDOG_EXEMPT_MASK(bit);
}
#endif

/* Return the PRETIMEOUT and EXPIRY events that are set and clear them.
 * Call it from watchdog_irq_handler before returning. */
static inline uint32_t prism_watchdog_take_events(prism_watchdog_regs_t *watchdog)
{
    uint32_t events = watchdog->irq_pending;
    watchdog->irq_pending = events;
    return events;
}

#ifdef __cplusplus
}
#endif
#endif
