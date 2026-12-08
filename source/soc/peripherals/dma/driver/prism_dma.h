/* DMA driver for prism_dma32_registers_v2 (docs/dma.md).
 *
 * Every function takes the controller's register pointer, such as PRISM_DMA,
 * and a channel below PRISM_DMA_CHANNELS. A transfer moves count units of
 * 1, 2 or 4 bytes; align both addresses to the unit size. The controller reads
 * and writes memory through the fabric, so follow the coherence rules in
 * docs/memory.md before handing it a buffer that a private cache holds. */
#ifndef PRISM_DMA_H
#define PRISM_DMA_H
#include <stdbool.h>
#include <stdint.h>
#include "prism_memory_map.h"

#ifdef __cplusplus
extern "C" {
#endif

#define PRISM_DMA_CHANNELS 2u
#define PRISM_DMA_ERRORS (PRISM_DMA_CHANNEL0_STATUS_READ_ERROR_MASK | \
                          PRISM_DMA_CHANNEL0_STATUS_WRITE_ERROR_MASK | \
                          PRISM_DMA_CHANNEL0_STATUS_CONFIGURATION_ERROR_MASK)

/* CONTROL flags for prism_dma_start. Every channel uses channel 0's layout.
 * size_log2 is 0, 1 or 2 for 1-, 2- or 4-byte units; request is a
 * PRISM_DMA_REQUEST_<NAME> value, or 0 to run without pacing. */
#define PRISM_DMA_SIZE(size_log2) ((uint32_t)(size_log2) << PRISM_DMA_CHANNEL0_CONTROL_SIZE_SHIFT)
#define PRISM_DMA_SOURCE_INCREMENT PRISM_DMA_CHANNEL0_CONTROL_SOURCE_INCREMENT_MASK
#define PRISM_DMA_DESTINATION_INCREMENT PRISM_DMA_CHANNEL0_CONTROL_DESTINATION_INCREMENT_MASK
#define PRISM_DMA_REQUEST(request) ((uint32_t)(request) << PRISM_DMA_CHANNEL0_CONTROL_REQUEST_SHIFT)

/* Word indexes into the array that prism_dma_channel returns. */
#define PRISM_DMA_WORD_SOURCE (PRISM_DMA_CHANNEL0_SOURCE_OFFSET / 4u)
#define PRISM_DMA_WORD_DESTINATION (PRISM_DMA_CHANNEL0_DESTINATION_OFFSET / 4u)
#define PRISM_DMA_WORD_COUNT (PRISM_DMA_CHANNEL0_COUNT_OFFSET / 4u)
#define PRISM_DMA_WORD_CONTROL (PRISM_DMA_CHANNEL0_CONTROL_OFFSET / 4u)
#define PRISM_DMA_WORD_STATUS (PRISM_DMA_CHANNEL0_STATUS_OFFSET / 4u)

/* The channel's register words, laid out as channel 0's. */
static inline volatile uint32_t *prism_dma_channel(prism_dma_regs_t *dma, uint32_t channel)
{
    uintptr_t stride = PRISM_DMA_CHANNEL1_SOURCE_OFFSET - PRISM_DMA_CHANNEL0_SOURCE_OFFSET;
    return (volatile uint32_t *)((uintptr_t)dma + PRISM_DMA_CHANNEL0_SOURCE_OFFSET + stride * channel);
}

/* Program and start one transfer on an idle channel; flags combine the
 * PRISM_DMA_SIZE, _INCREMENT and PRISM_DMA_REQUEST values. Starting clears the
 * channel's DONE and error flags. A misaligned address or unconnected request
 * sets CONFIGURATION_ERROR instead of starting. */
static inline void prism_dma_start(prism_dma_regs_t *dma, uint32_t channel, uintptr_t source,
                                   uintptr_t destination, uint32_t count, uint32_t flags)
{
    volatile uint32_t *words = prism_dma_channel(dma, channel);
    words[PRISM_DMA_WORD_SOURCE] = (uint32_t)source;
    words[PRISM_DMA_WORD_DESTINATION] = (uint32_t)destination;
    words[PRISM_DMA_WORD_COUNT] = count;
    words[PRISM_DMA_WORD_CONTROL] = PRISM_DMA_CHANNEL0_CONTROL_ENABLE_MASK | flags;
}

/* True while the channel is enabled or a unit is in flight. */
static inline bool prism_dma_busy(prism_dma_regs_t *dma, uint32_t channel)
{
    return (prism_dma_channel(dma, channel)[PRISM_DMA_WORD_STATUS] &
            PRISM_DMA_CHANNEL0_STATUS_BUSY_MASK) != 0;
}

/* Wait for the channel to stop, clear its DONE and error flags and return the
 * final STATUS: PRISM_DMA_CHANNEL0_STATUS_DONE_MASK alone means every unit
 * transferred. After an error, SOURCE, DESTINATION and COUNT name the failed
 * unit. */
static inline uint32_t prism_dma_wait(prism_dma_regs_t *dma, uint32_t channel)
{
    volatile uint32_t *status = &prism_dma_channel(dma, channel)[PRISM_DMA_WORD_STATUS];
    uint32_t value;
    do {
        value = *status;
    } while (value & PRISM_DMA_CHANNEL0_STATUS_BUSY_MASK);
    *status = value;
    return value;
}

/* Stop a running transfer. A unit already in flight completes; wait with
 * prism_dma_wait before reusing the channel. */
static inline void prism_dma_stop(prism_dma_regs_t *dma, uint32_t channel)
{
    prism_dma_channel(dma, channel)[PRISM_DMA_WORD_CONTROL] = 0;
}

/* Let the channels in mask (bit c is channel c) raise the DMA interrupt while
 * they hold DONE or an error. dma_irq_handler clears a channel's flags with
 * prism_dma_wait or a STATUS write. */
static inline void prism_dma_set_irq_enable(prism_dma_regs_t *dma, uint32_t channels)
{
    dma->irq_enable = channels;
}

#ifdef __cplusplus
}
#endif
#endif
