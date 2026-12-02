#ifndef PRISM_IMAGE_H
#define PRISM_IMAGE_H

// prism_ram_app_v4: 36-byte header at RAM origin, emitted by image.S.
// Keep these byte offsets, app_image_t and linker.ld's interrupt slots
// in the same order. Addresses are absolute RV32 addresses; image_end and
// bss_end are exclusive. See docs/uart_upload.md for the loader checks.
#define APP_MAGIC 0x344d5250
#define APP_HEADER_BYTES 36
#define APP_BSS_START 8
#define APP_BSS_END 12
#define APP_MAIN 20

#ifndef __ASSEMBLER__
#include <stdint.h>
typedef struct {
    uint32_t magic; // 0x00: APP_MAGIC, bytes "PRM4" in little-endian memory
    uint32_t image_end; // 0x04: end of uploaded bytes, including initialized data
    uint32_t bss_start; // 0x08: first byte the boot service clears before SDK startup
    uint32_t bss_end;
    uint32_t stack_bottom; // 0x10: __app_limit, below the reserved stack/diagnostics
    uint32_t main; // 0x14: __app_entry restores initialized data before entering main
    uint32_t irq_handlers[3]; // 0x18..0x20: timer, software, external dispatcher
} app_image_t;
// ROM calls this only after validating the image and synchronizing code stores.
// Clears application BSS, resets sp and enters the SDK startup; return parks.
void boot_enter_application(void) __attribute__((noreturn));
#endif
#endif
