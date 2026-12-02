OUTPUT_ARCH(riscv)
ENTRY(_start)
INCLUDE memory.ld
/* ELF segment flags: 5 = R|X, 6 = R|W. */
PHDRS {
    code PT_LOAD FLAGS(5);
    data PT_LOAD FLAGS(6);
}
SECTIONS {
    .text : { KEEP(*(.text.start)) *(.text .text.*) } > RAM :code
    . = ALIGN(256);
    .rodata : { *(.rodata .rodata.* .srodata .srodata.*) } > RAM :code
    .data : { *(.data .data.* .sdata .sdata.*) } > RAM :data
    .bss (NOLOAD) : {
        *(.bss .bss.* .sbss .sbss.*) *(COMMON)
        . = ALIGN(4);
        __unchecked_start = .;
        *(.unchecked .unchecked.*)
        . = ALIGN(4);
        __unchecked_end = .;
    } > RAM :data
    __image_end = .;
    __stack_top = ORIGIN(RAM) + LENGTH(RAM);
    /DISCARD/ : { *(.comment .note.* .eh_frame .riscv.attributes) }
}
ASSERT(HART_COUNT > 1 || __image_end < __stack_top - 8192, "Benchmark image leaves less than 8 KiB stack")
ASSERT(HART_COUNT == 1 || __image_end <= __stack_top, "Benchmark image and hart stacks exceed RAM")
