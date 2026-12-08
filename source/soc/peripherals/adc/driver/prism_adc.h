/* ADC driver for prism_adc32_registers_v1 (docs/adc.md).
 *
 * Every function takes the device's register pointer, such as PRISM_ADC.
 * The device holds one sample of the selected channel; a matching sample
 * that arrives while the slot is full is dropped and sets OVERRUN. */
#ifndef PRISM_ADC_H
#define PRISM_ADC_H
#include <stdbool.h>
#include <stdint.h>
#include "prism_memory_map.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Capture samples of channel, an XADC channel number that docs/adc.md lists;
 * other values return a bus error. Changing the channel or enable clears the
 * slot and OVERRUN. */
static inline void prism_adc_start(prism_adc_regs_t *adc, uint32_t channel)
{
    adc->channel = channel;
    adc->control = PRISM_ADC_CONTROL_ENABLE_MASK;
}

static inline void prism_adc_stop(prism_adc_regs_t *adc)
{
    adc->control = 0;
}

/* Consume the held sample into *data (the 16-bit converter result) and
 * return true, or return false if the slot is empty. One full-word read
 * returns the data and channel tag of the same sample. */
static inline bool prism_adc_try_read(prism_adc_regs_t *adc, uint16_t *data)
{
    uint32_t sample = adc->sample;
    if (!(sample & PRISM_ADC_SAMPLE_VALID_MASK)) {
        return false;
    }
    *data = (uint16_t)((sample & PRISM_ADC_SAMPLE_DATA_MASK) >> PRISM_ADC_SAMPLE_DATA_SHIFT);
    return true;
}

/* Wait for a sample and consume it; capture must be running. */
static inline uint16_t prism_adc_read(prism_adc_regs_t *adc)
{
    uint16_t data;
    while (!prism_adc_try_read(adc, &data)) {
    }
    return data;
}

/* Return whether a sample was dropped since the last call, and clear OVERRUN. */
static inline bool prism_adc_take_overrun(prism_adc_regs_t *adc)
{
    bool overrun = (adc->status & PRISM_ADC_STATUS_OVERRUN_MASK) != 0;
    if (overrun) {
        adc->irq_pending = PRISM_ADC_IRQ_PENDING_OVERRUN_MASK;
    }
    return overrun;
}

/* Choose the PRISM_ADC_IRQ_ENABLE_*_MASK events that raise the ADC interrupt.
 * In adc_irq_handler, prism_adc_try_read clears SAMPLE_VALID by consuming the
 * sample. */
static inline void prism_adc_set_irq_enable(prism_adc_regs_t *adc, uint32_t events)
{
    adc->irq_enable = events;
}

#ifdef __cplusplus
}
#endif
#endif
