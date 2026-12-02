#include "image.h"
// RAM application header consumed by the boot service and trap dispatcher.
// linker.ld places it at RAM origin; image.h defines the byte offsets.
.section .app_header,"a"
.word APP_MAGIC
.word __image_end
.word __bss_start
.word __bss_end
.word __app_limit
.word __app_entry

// The first two slots accept void callbacks. The dispatcher takes a claim ID.
.word timer_irq_handler
.word software_irq_handler
.word prism_dispatch_external_irq

// The uploaded load copy stays separate from writable data across resets.
// ROM clears BSS and supplies sp/ra before entering this routine.
.option norvc
.option norelax
.section .text.start,"ax"
.global __app_entry
__app_entry:
    la t0, __data_load
    la t1, __data_start
    la t2, __data_end
app_copy_data:
    bgeu t1, t2, app_main
    lw a0, 0(t0)
    sw a0, 0(t1)
    addi t0, t0, 4
    addi t1, t1, 4
    j app_copy_data
app_main:
    tail main
