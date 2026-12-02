#include "trap.h"

// Supply a callback that acknowledges its source before enabling the source.
// The boot service acknowledges controller MSIP before calling software_irq_handler.
__attribute__((weak)) void timer_irq_handler(void)
{
}
__attribute__((weak)) void software_irq_handler(void)
{
}
__attribute__((weak)) void external_irq_handler(void)
{
}
