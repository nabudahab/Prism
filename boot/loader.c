#include <stdint.h>
#include "prism_memory_map.h"
#include "riscv.h"
#include "image.h"

// ROM UART upload service. See docs/uart_upload.md for the full wire format
// and the matching host uploader; image.h defines the application header ABI.
// The linker places the application header at the word-aligned RAM origin.
extern uint8_t __app_start[] __attribute__((aligned(4)));
extern uint8_t __app_limit[];
// UART_CLOCK_HZ, BAUD and RX_TIMEOUT_CYCLES (CPU cycles) arrive as -D flags
// from loader_defines() in scripts/firmware.py.
#ifndef PRISM_BOOT_UART_BASE
#define PRISM_BOOT_UART_BASE PRISM_UART_BASE
#endif
#define UART ((prism_uart_regs_t *)(uintptr_t)PRISM_BOOT_UART_BASE)
#define RX_ERRORS (PRISM_UART_STATUS_OVERRUN_MASK | PRISM_UART_STATUS_FRAME_ERROR_MASK)

static void send_byte(uint8_t byte)
{
    while (!(UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
    }
    UART->tx = byte;
}

// Each call starts a fresh RX_TIMEOUT_CYCLES deadline in CPU cycles, so the
// timeout bounds the wait for one byte, including each header/payload byte.
// RX consumption wins over timeout if both are observed in the same poll.
static int receive_byte(void)
{
    uint32_t start = cycles();
    for (;;) {
        uint32_t status = UART->status;
        if (status & RX_ERRORS) {
            // A framing error or overrun invalidates this byte. Clear the
            // sticky errors and consume any held byte before marker retry.
            UART->status = RX_ERRORS;
            (void)UART->rx;
            return -1;
        }
        if (status & PRISM_UART_STATUS_RX_VALID_MASK) {
            return UART->rx & 0xff;
        }
        if ((uint32_t)(cycles() - start) >= RX_TIMEOUT_CYCLES) {
            return -1;
        }
    }
}

// Header words arrive least-significant byte first; failure discards the word.
static int receive_word(uint32_t *word)
{
    *word = 0;
    for (unsigned shift = 0; shift < 32; shift += 8) {
        int byte = receive_byte();
        if (byte < 0) {
            return 0;
        }
        *word |= (uint32_t)byte << shift;
    }
    return 1;
}

static void wait_for_host(void)
{
    // Scan indefinitely for PRSM. A timeout/error drops the partial match;
    // a new P can immediately start another. PBL3 tells the host to send its
    // length/CRC header only after this marker has been recognized.
    const char marker[] = "PRSM";
    unsigned matched = 0;
    while (matched < 4) {
        int byte = receive_byte();
        if (byte == marker[matched]) {
            ++matched;
        }
        else {
            matched = byte == 'P' ? 1 : 0;
        }
    }
    send_byte('P');
    send_byte('B');
    send_byte('L');
    send_byte('3');
}

static int valid_image(uint32_t length, uint32_t magic)
{
    const app_image_t *app = (const void *)__app_start;
    uint32_t base = (uintptr_t)__app_start;
    uint32_t limit = (uintptr_t)__app_limit;
    // Uploaded bytes and BSS stay below the reserved stack/diagnostics area.
    // The header must describe exactly the received extent, with word-aligned
    // image/BSS ends so start.S can clear BSS using word stores.
    if (length < APP_HEADER_BYTES || length > limit - base) {
        return 0;
    }
    if (magic != APP_MAGIC || app->image_end != base + length) {
        return 0;
    }
    if ((app->image_end | app->bss_start | app->bss_end) & 3) {
        return 0;
    }
    if (app->bss_start < app->image_end || app->bss_end < app->bss_start) {
        return 0;
    }
    if (app->bss_end > limit || app->stack_bottom != limit) {
        return 0;
    }
    // All entry addresses are halfword aligned and inside uploaded bytes
    // beyond the header, including the default callbacks and the dispatcher.
    if (app->main & 1) {
        return 0;
    }
    if (app->main < base + APP_HEADER_BYTES || app->main >= app->image_end) {
        return 0;
    }
    for (unsigned i = 0; i < sizeof app->irq_handlers / sizeof app->irq_handlers[0]; ++i) {
        uint32_t handler = app->irq_handlers[i];
        if ((handler & 1) || handler < base + APP_HEADER_BYTES || handler >= app->image_end) {
            return 0;
        }
    }
    return 1;
}

// Entry n is the reflected CRC32 of the four bits n, for the polynomial
// 0xedb88320, the bit-reversed IEEE 0x04c11db7.
static const uint32_t crc_nibble[16] = {
    0x00000000u, 0x1db71064u, 0x3b6e20c8u, 0x26d930acu,
    0x76dc4190u, 0x6b6b51f4u, 0x4db26158u, 0x5005713cu,
    0xedb88320u, 0xf00f9344u, 0xd6d6a3e8u, 0xcb61b38cu,
    0x9b64c2b0u, 0x86d3d2d4u, 0xa00ae278u, 0xbdbdf21cu
};

static uint32_t crc_update(uint32_t crc, uint32_t byte)
{
    crc ^= byte;
    crc = (crc >> 4) ^ crc_nibble[crc & 0xf];
    return (crc >> 4) ^ crc_nibble[crc & 0xf];
}

static char receive_image(uint32_t length, uint32_t expected_crc)
{
    volatile uint8_t *ram = __app_start;
    volatile app_image_t *app = (void *)__app_start;
    uint32_t magic = 0;
    // Invalidate the retained image before writing its replacement. Hold the
    // first four received bytes separately until CRC and header checks pass.
    // The UART holds one unread byte, so a slow core that has not returned to
    // receive_byte() when the next one ends overruns: the loop only stores.
    app->magic = 0;
    fence();
    for (uint32_t i = 0; i < length; ++i) {
        int byte = receive_byte();
        if (byte < 0) {
            return 'E'; // timeout or UART receive error; partial image stays invalid
        }
        if (i < 4) {
            magic |= (uint32_t)byte << (8 * i);
        }
        else {
            ram[i] = (uint8_t)byte;
        }
    }

    // Reflected IEEE CRC32 over the held magic and the stored image;
    // initial/final inversion matches the host's zlib.crc32.
    uint32_t crc = UINT32_MAX;
    for (uint32_t i = 0; i < length; ++i) {
        crc = crc_update(crc, i < 4 ? magic >> (8 * i) & 0xff : ram[i]);
    }
    if (~crc != expected_crc) {
        return 'C'; // CRC mismatch; magic remains invalid
    }
    if (valid_image(length, magic)) {
        // Make the image visible before the magic that lets secondary harts dispatch into it.
        fence();
        app->magic = magic;
        return 'K'; // CRC and structural header checks pass; application entry follows
    }
    return 'L'; // invalid application header; leave the image invalid for restart
}

static void run_application(void)
{
    // Prism fences clean this hart's dirty D-cache lines to memory. FENCE.I
    // then invalidates its I-cache before entry; a secondary's first RAM fetch
    // reads the published code from memory through its own I-cache.
    fence();
    fence_i();
    boot_enter_application();
}

void loader_main(unsigned restart)
{
    const app_image_t *app = (const void *)__app_start;
    // A valid restart preserves the UART state selected by EXEMPT, including
    // a transfer still on the wire. Reset devices expose their register defaults.
    if (restart && valid_image(app->image_end - (uintptr_t)__app_start, app->magic)) {
        run_application();
    }
    // Finish any preserved transmission before changing the upload baud rate.
    while (!(UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
    }
    UART->divider = (UART_CLOCK_HZ + BAUD / 2) / BAUD; // peripheral clocks per bit, rounded to nearest

    for (;;) {
        wait_for_host();
        uint32_t length;
        uint32_t crc;
        // After PBL3, receive length then expected CRC, both little-endian.
        if (!receive_word(&length) || !receive_word(&crc)) {
            send_byte('E'); // incomplete header or UART receive error
            continue;
        }
        // Reject lengths before accepting any payload stores into RAM.
        if (length < APP_HEADER_BYTES || length > (uintptr_t)__app_limit - (uintptr_t)__app_start) {
            send_byte('L'); // length cannot hold the header or overlaps reserved RAM
            continue;
        }
        send_byte('H'); // header accepted: host may stream exactly length bytes
        char result = receive_image(length, crc);
        send_byte(result);
        if (result == 'K') {
            // Finish the acknowledgement before the application uses UART.
            // K confirms received bytes/header, before application execution.
            while (!(UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
            }
            run_application();
        }
        // Every rejection returns to PRSM scanning for a fresh host attempt.
    }
}
