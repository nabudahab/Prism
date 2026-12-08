/* GPIO driver for prism_gpio_registers_v1 (docs/peripherals.md#gpio).
 *
 * Every function takes a bank's register pointer, such as PRISM_GPIO_A. Bit n
 * of each mask is pin n; a bank has eight pins. SET, CLEAR and TOGGLE change
 * only the named bits in one store, so harts and handlers can share a bank
 * without a read-modify-write of OUTPUT. */
#ifndef PRISM_GPIO_H
#define PRISM_GPIO_H
#include <stdint.h>
#include "prism_memory_map.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Drive the pins in outputs from OUTPUT and release the others. */
static inline void prism_gpio_set_outputs(prism_gpio_regs_t *gpio, uint32_t outputs)
{
    gpio->output_enable = outputs;
}

static inline void prism_gpio_write(prism_gpio_regs_t *gpio, uint32_t levels)
{
    gpio->output = levels;
}

static inline void prism_gpio_set(prism_gpio_regs_t *gpio, uint32_t pins)
{
    gpio->set = pins;
}

static inline void prism_gpio_clear(prism_gpio_regs_t *gpio, uint32_t pins)
{
    gpio->clear = pins;
}

static inline void prism_gpio_toggle(prism_gpio_regs_t *gpio, uint32_t pins)
{
    gpio->toggle = pins;
}

/* Sampled pin levels; inputs are not debounced. */
static inline uint32_t prism_gpio_read(prism_gpio_regs_t *gpio)
{
    return gpio->input;
}

/* Select which edges each pin records, discard old events, then let the pins
 * in enable raise the bank's interrupt. IRQ_PENDING records selected edges
 * whatever enable holds. */
static inline void prism_gpio_configure_irq(prism_gpio_regs_t *gpio, uint32_t rising, uint32_t falling,
                                            uint32_t enable)
{
    gpio->irq_enable = 0;
    gpio->irq_rise = rising;
    gpio->irq_fall = falling;
    gpio->irq_pending = UINT32_MAX;
    gpio->irq_enable = enable;
}

/* Return the recorded edges and clear exactly those bits. Call it from the
 * bank's <name>_irq_handler so the event is clear before the claim completes;
 * an edge on the clearing clock stays pending. */
static inline uint32_t prism_gpio_take_edges(prism_gpio_regs_t *gpio)
{
    uint32_t edges = gpio->irq_pending;
    gpio->irq_pending = edges;
    return edges;
}

#ifdef __cplusplus
}
#endif
#endif
