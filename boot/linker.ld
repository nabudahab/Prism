OUTPUT_ARCH(riscv)
ENTRY(__entry)
INCLUDE memory.ld
INCLUDE runtime.ld

/* BOOT_IMAGE selects ROM; an application is linked into RAM.
   RAW_IMAGE permits verification programs with their own _start. */
__entry = (DEFINED(BOOT_IMAGE) || DEFINED(RAW_IMAGE)) ? _start : __app_entry;
__image_start = DEFINED(BOOT_IMAGE) ? ORIGIN(ROM) : ORIGIN(RAM);
__app_start = ORIGIN(RAM);
__app_limit = ORIGIN(RAM) + LENGTH(RAM) - HART_COUNT * STACK_SIZE;
__stack_top = ORIGIN(RAM) + LENGTH(RAM);
__hart_stack_bytes = STACK_SIZE;

/* Fixed RAM slots shared by ROM dispatch and application linking. */
__timer_irq_handler_ptr = __app_start + 24;
__software_irq_handler_ptr = __app_start + 28;
__external_irq_dispatch_ptr = __app_start + 32;
PROVIDE(last_fault = __app_limit);

/* ELF segment flags: 5 = R|X, 6 = R|W. */
PHDRS {
    code PT_LOAD FLAGS(5);
    data PT_LOAD FLAGS(6);
    bss PT_LOAD FLAGS(6);
}

SECTIONS {
    .header __image_start : { KEEP(*(.app_header)) } :code
    .text ALIGN(4) : { KEEP(*(.text.start)) *(.text .text.*) . = ALIGN(4); } :code
    .rodata ALIGN(4) : { *(.rodata .rodata.* .srodata .srodata.*) . = ALIGN(4); } :code
    __data_load = ADDR(.rodata) + SIZEOF(.rodata);
    /* Applications reserve the uploaded load copy before writable data. Starting
       .data at its own alignment keeps fill out of the section, so its size, and
       with it the load copy's end, does not depend on where it lands. */
    .data (DEFINED(BOOT_IMAGE) && DEFINED(RAW_IMAGE) ? ORIGIN(RAM) :
           DEFINED(BOOT_IMAGE) || DEFINED(RAW_IMAGE) ? __data_load :
           ALIGN(__data_load + SIZEOF(.data), MAX(4, ALIGNOF(.data))))
        : AT (__data_load) {
        __data_start = .;
        *(.data .data.* .sdata .sdata.*)
        . = ALIGN(4);
        __data_end = .;
    } :data
    __image_end = __data_load + SIZEOF(.data);

    /* Boot diagnostics occupy the bottom 16 bytes of the stack reservation. */
    .bss (DEFINED(BOOT_IMAGE) && !DEFINED(RAW_IMAGE) ? __app_limit : ALIGN(4)) (NOLOAD) : AT (ADDR(.bss)) {
        __bss_start = .;
        *(.bss .bss.* .sbss .sbss.*) *(COMMON)
        . = ALIGN(4);
        __unchecked_start = .;
        *(.unchecked .unchecked.*)
        . = ALIGN(4);
        __unchecked_end = .;
        __bss_end = .;
    } :bss
    /DISCARD/ : { *(.comment .note.* .eh_frame .riscv.attributes) }
}
/* Raw RAM fixtures own the whole bank. ROM-loaded applications reserve hart stacks. */
ASSERT(__image_end <= (DEFINED(BOOT_IMAGE) ? ORIGIN(ROM) + LENGTH(ROM) :
                       DEFINED(RAW_IMAGE) ? __stack_top : __app_limit), "Image exceeds available memory")
ASSERT(__bss_end <= (DEFINED(RAW_IMAGE) ? ORIGIN(RAM) + LENGTH(RAM) : DEFINED(BOOT_IMAGE) ? __app_limit + 16 : __app_limit), "BSS exceeds available memory")
ASSERT(DEFINED(RAW_IMAGE) ? 1 : DEFINED(BOOT_IMAGE) ? SIZEOF(.data) == 0 : SIZEOF(.header) == 36, "Boot data or application header is invalid")
ASSERT(DEFINED(RAW_IMAGE) ? 1 : DEFINED(BOOT_IMAGE) ? boot_restart == ORIGIN(ROM) + 0x40 : 1, "Restart entry must be at ROM + 0x40")
ASSERT(DEFINED(BOOT_IMAGE) || DEFINED(RAW_IMAGE) || __image_end <= __data_start, "Data load copy overlaps writable data")
ASSERT(STACK_SIZE >= 512, "Boot requires at least 512 reserved bytes")
