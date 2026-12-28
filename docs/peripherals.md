# Use the supplied peripherals

Control the timer, interrupt controller, GPIO, UART, SPI and PWM that your [SoC](glossary.md) installs, on the board you programmed.

## Before you start

- [Check your SoC and system manifests](nexys_video_quickstart.md#1-check-your-soc-and-system-manifests)
- [Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga)
- [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink)
- [Set CROSS_COMPILE](getting-started.md#3-set-cross_compile)
- [Register-bus timing](interfaces.md#mmio-and-clock-crossing)
- [Rebuild steps after hardware edits](configuration.md#after-a-hardware-change)

## Register conventions, names and interrupts

These rules apply to every peripheral in this guide and in the [I2C](i2c.md),
[QSPI](qspi.md), [ADC](adc.md), [watchdog](watchdog.md), [DMA](dma.md) and [RayFlex](rayflex.md) guides.

### Register access

Each register is a 32-bit word at its offset from the device's base address.
The register tables use these access codes:

| Code | Meaning |
| --- | --- |
| RW | Software reads and writes it |
| RO | Read-only |
| WO | Write-only; reads return zero |
| W1C | Write one to clear: writing 1 to a bit clears it, and writing 0 leaves it |

RO/W1C marks a register whose bits record events: read it to see them. Writing
1 clears the bits that the device's Registers section describes as W1C. UART
RX_VALID is the one event bit that W1C leaves set; reading RX clears it.
In every supplied device, an event on the same clock edge as the W1C that
clears it stays set. Each device's Registers section
says which writes need byte 0 of the word enabled and which merge every enabled
byte. The generated structures use `uint32_t` fields, so ordinary C assignments
make full-word accesses.

A write to a read-only register behaves differently by device:

| Device | A write to a read-only register |
| --- | --- |
| Interrupt controller, GPIO, PWM, I2C, ADC, watchdog | Returns a bus error and changes nothing |
| UART, SPI with its QSPI registers, DMA, RayFlex | Is ignored and completes normally |

A bus error makes the load or store raise an access fault. The
[boot service](glossary.md) then stops that
[hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts)
and stores the cause in `last_fault`.

### C names

The key of each `[peripherals.<name>]` block in your SoC manifest is the device
name, such as `gpio_a` or `uart`. `make sdk` writes `prism_memory_map.h` with
these names for every installed device. `<NAME>` is the device name in
uppercase. `<component>` is the `name` key of the device's component manifest,
and `<COMPONENT>` is that name in uppercase.

| C name | Comes from | Example |
| --- | --- | --- |
| `PRISM_<NAME>`: pointer to the registers | Device name | `PRISM_GPIO_A` |
| `PRISM_<NAME>_BASE`, `PRISM_<NAME>_BYTES` | Device name | `PRISM_GPIO_A_BASE`, the region base plus the block's `offset` |
| `prism_<component>_regs_t` | Component name | `prism_gpio_regs_t`, shared by GPIO A and GPIO B |
| `PRISM_<COMPONENT>_<REGISTER>_OFFSET`, `_<FIELD>_MASK`, `_<FIELD>_SHIFT` | Component name | `PRISM_UART_STATUS_TX_READY_MASK` |
| `PRISM_IRQ_<NAME>_BIT`, `_MASK`, `_CLAIM_ID` | Device name, with a routed interrupt | `PRISM_IRQ_GPIO_A_MASK` |
| `PRISM_<NAME>_CLOCK_HZ`, in [`prism_clocks.h`](firmware.md#clock-rates) | Device name, with an SDK made from a system manifest | `PRISM_UART_CLOCK_HZ` |
| `<name>_irq_handler` | Device name, with a routed interrupt | `gpio_a_irq_handler` |
| `PRISM_WATCHDOG_EXEMPT_<NAME>` | Device name, with an `[exempt]` entry | `PRISM_WATCHDOG_EXEMPT_GPIO_A` |

Choose device names that keep the macros in your SDK distinct. For example,
on a system with hart 0, a device named `hart0` would give both clocks the
name `PRISM_HART0_CLOCK_HZ`. The SDK reports the conflicting macro.

[Add or remove a peripheral](configuration.md#5-add-or-remove-a-peripheral)
explains how the device name selects the device's region and interrupt source.
After you change your SoC or system manifest, [refresh the SDK](firmware.md#5-refresh-the-sdk)
so the headers match it.

### Interrupts

A device interrupt reaches a hart only when four enables are set: the event's bit
in the device's IRQ_ENABLE, the source's bit in the interrupt controller's ENABLE,
`mie.MEIE` (bit 11) and `mstatus.MIE` (bit 3). The
[`mie`](https://docs.riscv.org/reference/isa/v20260120/priv/machine.html#2-1-1-9-machine-interrupt-mip-and-mie-registers)
bits are per hart, so set them only on the hart that services the device.

Each device with a routed interrupt gets three macros. For the `spi` device in your SoC:

| Macro | Value | Use it for |
| --- | --- | --- |
| `PRISM_IRQ_SPI_BIT` | 3 | The source number from the map's `[interrupts]` table: PRIORITY_3 holds the source's priority, and the lower number wins a priority tie |
| `PRISM_IRQ_SPI_MASK` | `0x8`, which is `1 << 3` | The source's bit in ENABLE_SET, ENABLE_CLEAR, PENDING, ACTIVE and PRESENT |
| `PRISM_IRQ_SPI_CLAIM_ID` | 4, the source number plus 1 | The value CURRENT_IRQ returns when it claims the source |

To set a priority from the source number, write the PRIORITY word it indexes:

```c
*(volatile uint32_t *)(PRISM_IRQ_BASE + PRISM_IRQ_PRIORITY_0_OFFSET + 4u * PRISM_IRQ_SPI_BIT) = 12u;
```

Every installed device whose interrupt routes to the interrupt controller also
gets a handler name, `<name>_irq_handler`, which `prism_irq_handlers.h`
declares. Define it in your application as a `void` function with no arguments.
When the device interrupts:

1. The boot service reads CURRENT_IRQ, which claims the source and returns its claim ID.
2. It passes the claim ID to your application's generated dispatcher, which
   calls `<name>_irq_handler`, or `external_irq_handler` when you did not define it.
3. After the handler returns, the boot service runs a fence, so the handler's
   device writes complete, then writes the claim ID back to CURRENT_IRQ to complete the claim.

A handler therefore clears its device's event and leaves CURRENT_IRQ alone.
The timer and software interrupts call `timer_irq_handler` and
`software_irq_handler` instead. [Interrupt callbacks](firmware.md#interrupt-callbacks)
give the rules every handler follows.

## Timer

### What it does

The timer holds MTIME, a 64-bit count of peripheral clocks, and MTIMECMP, a 64-bit
deadline. While MTIME ≥ MTIMECMP it requests machine timer interrupt 7 on every hart.

### Add it to your SoC manifest

Your SoC manifest installs the timer as `[peripherals.timer]`. A timer's interrupt
drives the CPU timer input by default, without the interrupt controller, so the
timer has no `PRISM_IRQ_TIMER_*` macros or generated handler; `timer_irq_handler` serves it.

### Registers

| Offset | Name | Access | What it does |
| --- | --- | --- | --- |
| `0x00` | MTIME_LOW | RW | Low 32 bits of the running 64-bit clock count |
| `0x04` | MTIME_HIGH | RW | High 32 bits of the clock count |
| `0x08` | MTIMECMP_LOW | RW | Low 32 bits of the interrupt deadline |
| `0x0c` | MTIMECMP_HIGH | RW | High 32 bits of the interrupt deadline |

MTIME adds one on every peripheral clock and wraps at 2^64. The timer interrupt is high
while MTIME ≥ MTIMECMP, compared as unsigned 64-bit values. Both registers reset to zero,
so the interrupt is pending from the first clock after reset: write a deadline before
setting `mie.MTIE`. To acknowledge the interrupt, raise MTIMECMP above MTIME.
A write to either register replaces its enabled bytes; a write to MTIME also skips that clock's increment.

Read high/low/high across rollover; write compare low=`UINT32_MAX`, high, then final low to avoid an early deadline.

### Use it from C

Replace `local/blink/main.c` with the timer-driven blink in
[Handle interrupts](firmware.md#3-handle-interrupts), then build and upload it as in
[Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink).
Expect LED 0 to toggle every half second. Edit its
`PRISM_TIMER_CLOCK_HZ / 2u` interval for a different delay.

### Connect it to board pins

The timer has no board pins. The timer-driven blink shows its interrupt on LED 0
through GPIO A's supplied LED route.

### Test it

```sh
make sim source/soc/peripherals/timer/component.toml
make sim configs/duo.toml CASE=peripheral_irq
make sim configs/base.toml CASE=application_wfi
```

Expect `PASS timer_tb`, then `PASS soc_peripherals_tb case=peripheral_irq`, which checks
the timer interrupt level at your SoC's peripheral bank. `application_wfi` needs one
hart, so it runs on `configs/base.toml`; expect `PASS system_tb case=application_wfi`
after the timer wakes the core from WFI.
`make sim configs/duo.toml COVERS=timer` runs the timer component suite and every applicable SoC case tagged `timer`.

## Interrupt controller

### What it does

The controller combines up to 32 device interrupt levels, its sources, into machine
external interrupt 11 on every hart. Software claims the winning source by reading
CURRENT_IRQ and completes the claim by writing the same claim ID back. Higher
priorities win, the lower source number breaks a tie, and priority zero is eligible.
Each hart also has a retained MSIP bit that raises machine software interrupt 3 on that hart.

### Add it to your SoC manifest

Your SoC manifest installs the controller as `[peripherals.irq]`. Each device with an
external interrupt connects to the map source with its device name, and
`interrupt = false` in a device's block leaves its interrupt unconnected.

### Registers

Bit n of PENDING, ENABLE, ACTIVE, ENABLE_SET, ENABLE_CLEAR and PRESENT refers to
interrupt source n; the memory map's `[interrupts]` table assigns source numbers,
such as `gpio_a = 0` and `uart = 2`. Bit h of MSIP, MSIP_SET and MSIP_CLEAR
refers to hart h.

| Offset | Name | Access | What it does |
| --- | --- | --- | --- |
| `0x00` | PENDING | RO | Bit n is 1 while source n's device requests an interrupt |
| `0x04` | ENABLE | RW | Bit n allows source n to interrupt the CPU |
| `0x08` | ACTIVE | RO | Sources that are pending, enabled and not being serviced |
| `0x0c` | ENABLE_SET | RW | Writing 1 to bit n enables source n; reads ENABLE |
| `0x10` | ENABLE_CLEAR | RW | Writing 1 to bit n disables source n; reads ENABLE |
| `0x14` | PRESENT | RO | Bit n is 1 when your SoC manifest connects a device to source n |
| `0x18` | CURRENT_IRQ | RW | Read to claim the winning source; write its claim ID back to complete it |
| `0x1c` | MSIP | RO | Bit h is 1 while hart h has a pending software interrupt |
| `0x20` | MSIP_SET | RW | Writing 1 to bit h sets it in MSIP; reads MSIP |
| `0x24` | MSIP_CLEAR | RW | Writing 1 to bit h clears it in MSIP; reads MSIP |
| `0x100 + 4*n` | PRIORITY_n | RW | Priority of source n, for n = 0 to 31 |

A full-word CURRENT_IRQ read claims the winning source and returns its claim ID,
the source number plus one, in bits 5:0, or zero when nothing can be claimed;
retry while ACTIVE is nonzero. Complete a claim by writing the entire returned
claim ID back. Completion clears only the in-service bit, so clear the device
first. Each PRIORITY_n word holds a priority from 0 to 15 in bits 3:0 and resets to 1.

ENABLE alone masks a source. A claimed source stays out of ACTIVE, and so cannot win again,
until software completes its claim. PENDING, ENABLE and ACTIVE bits of sources absent from
PRESENT read zero, and ENABLE writes cannot set them. ENABLE, ENABLE_SET, ENABLE_CLEAR,
MSIP_SET and MSIP_CLEAR change only the bytes a store writes; PRIORITY_n changes only when
byte 0 is written. MSIP bits at or above `PRISM_HART_COUNT` read zero and ignore writes.
Reset clears ENABLE, the in-service set and MSIP.

These accesses return a bus error: writes to PENDING, ACTIVE, PRESENT or MSIP; CURRENT_IRQ
accesses that do not enable all four bytes; completing a claim ID outside the in-service set;
and offsets `0x28`–`0xff` and `0x180`–`0x1ff`.
The controller registers its winner each peripheral clock, so the CPU interrupt level
follows a source one peripheral clock later and can stay high for one clock after the
winner becomes ineligible.

### Use it from C

The boot service claims each external interrupt, calls the device's handler through
your application's dispatcher and then completes the claim, as
[Interrupts](#interrupts) describes. A handler clears its device's event and never
claims. Replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_irq_handlers.h"
#include "prism_memory_map.h"
#include "riscv.h"
#include "trap.h"

void gpio_a_irq_handler(void)
{
    uint32_t edges = PRISM_GPIO_A->irq_pending;
    PRISM_GPIO_A->irq_pending = edges; // clear the device before the boot service completes the claim
    PRISM_GPIO_A->toggle = edges;
}

int main(void)
{
    PRISM_GPIO_A->output = 0;
    PRISM_GPIO_A->output_enable = 0xffu;
    PRISM_GPIO_A->irq_rise = 0xffu;
    PRISM_GPIO_A->irq_pending = 0xffu;
    PRISM_GPIO_A->irq_enable = 0xffu;
    PRISM_IRQ->enable_set = PRISM_IRQ_GPIO_A_MASK;
    csr_set(mie, UINT32_C(1) << IRQ_EXTERNAL);
    csr_set(mstatus, UINT32_C(8)); // mstatus.MIE is bit 3
    for (;;) {
        wfi();
    }
}
```

Build and upload it as in [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink).
Expect each switch you move up to toggle its LED. Switch bounce can toggle an LED more than once.

To wake hart 1, publish its shared arguments and call `prism_wake_hart(1)` from `trap.h`.
The hart number must be below `PRISM_HART_COUNT`. The boot service acknowledges the
target's MSIP before calling `software_irq_handler` on that hart.
[Run code on both harts](firmware.md#4-run-code-on-both-harts) is a complete two-hart application.

### Connect it to board pins

The controller has no board pins. Its external interrupt reaches every hart, and each
MSIP bit reaches its own hart. Enable `mie.MEIE` on one hart: another hart that takes
the same interrupt reads an empty claim, and the boot service returns without calling a handler.

### Test it

```sh
make sim source/soc/peripherals/interrupt_controller/component.toml
make sim configs/duo.toml CASE=peripheral_irq
make sim configs/base.toml CASE=application_interrupts
```

Expect `PASS irq_controller_tb`, then `PASS soc_peripherals_tb case=peripheral_irq` for
claims, masks and the GPIO A, UART and SPI sources in your SoC's peripheral bank.
Handlers called through the boot service are checked on one hart, so
`application_interrupts` runs on `configs/base.toml`; expect
`PASS system_tb case=application_interrupts`.
`make sim configs/duo.toml COVERS=irq` runs the interrupt controller component suite and every applicable SoC case tagged `irq`.

## GPIO

### What it does

Each GPIO device is a bank of eight pins. Each pin has a sampled input, an output
level and an output enable, and can record its rising or falling edges as interrupt
events. SET, CLEAR and TOGGLE change chosen output bits in one store, without a
read-modify-write of OUTPUT. Banks with different device names, such as `gpio_a`
and `gpio_b`, share one register layout and keep separate state.

### Add it to your SoC manifest

Your SoC manifest installs GPIO A as `[peripherals.gpio_a]`. The supplied map also
reserves a region and an interrupt source for `gpio_b`;
[Edit your hardware](nexys_video_quickstart.md#4-edit-your-hardware) installs it
and connects it to the buttons.

### Registers

Each bank has these registers at its base. C reaches them through `PRISM_GPIO_A`,
`PRISM_GPIO_B` and so on, which share the type `prism_gpio_regs_t`.
Bit n refers to pin n; bits 31:8 read zero, and a write takes effect only when
byte 0 is enabled.

| Offset | Name | Access | What it does |
| --- | --- | --- | --- |
| `0x00` | INPUT | RO | Sampled level of each pin |
| `0x04` | OUTPUT | RW | Level each pin drives while its output is enabled |
| `0x08` | OUTPUT_ENABLE | RW | Bit n = 1 drives pin n from OUTPUT; 0 releases the pin |
| `0x0c` | SET | RW | Writing 1 to bit n sets OUTPUT bit n; reads OUTPUT |
| `0x10` | CLEAR | RW | Writing 1 to bit n clears OUTPUT bit n; reads OUTPUT |
| `0x14` | TOGGLE | RW | Writing 1 to bit n inverts OUTPUT bit n; reads OUTPUT |
| `0x18` | IRQ_ENABLE | RW | Bit n lets a pending edge on pin n raise the bank's interrupt |
| `0x1c` | IRQ_PENDING | RO/W1C | Bit n records a selected edge on pin n until software clears it |
| `0x20` | IRQ_RISE | RW | Bit n selects rising edges on pin n |
| `0x24` | IRQ_FALL | RW | Bit n selects falling edges on pin n |

Set both IRQ_RISE and IRQ_FALL bits to capture both edges of a pin. IRQ_PENDING records
selected edges whether or not IRQ_ENABLE is set.
Writes to INPUT and accesses to offsets `0x28`–`0x3f` return a bus error. Reset clears every register.
Inputs are sampled independently; debounce in software.

### Use it from C

Replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_memory_map.h"

int main(void)
{
    PRISM_GPIO_A->output = 0;
    PRISM_GPIO_A->output_enable = 0xffu;
    for (;;) {
        PRISM_GPIO_A->output = PRISM_GPIO_A->input; // switch n drives LED n
    }
}
```

Build and upload it as in [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink).
Expect each LED to follow its switch. After [installing GPIO B](nexys_video_quickstart.md#4-edit-your-hardware),
`PRISM_GPIO_B` reaches its registers the same way.

### Connect it to board pins

Your system manifest connects GPIO A output n to LED n and switch n to input n. These routes
have no enable, so the LEDs follow OUTPUT whatever OUTPUT_ENABLE holds.
[Change board pins](configuration.md#7-change-board-pins) moves GPIO A to Pmod JC with
per-pin direction, and [Edit your hardware](nexys_video_quickstart.md#4-edit-your-hardware)
connects GPIO B to the buttons. Each GPIO input bit takes one physical source, so a
bank whose inputs move to a Pmod uses all eight of its pins
([pin rules](fpga.md#4-connect-signals-to-board-pins)).

### Test it

```sh
make sim source/soc/peripherals/gpio/component.toml
make sim configs/duo.toml CASE=peripheral_gpio_single
```

Expect `PASS gpio_tb` for input sampling, output registers, byte enables, edge interrupts, errors and reset,
then `PASS system_tb case=peripheral_gpio_single` for GPIO A's registers through your SoC.
With GPIO B installed on a separate input, `CASE=peripheral_gpio` checks both banks.
When both banks share one input, `CASE=gpio_routes` checks both sets of outputs and
their routed interrupts on the same edge. The interrupt controller's
`peripheral_irq` case checks GPIO edge interrupts.
`make sim configs/duo.toml COVERS=gpio_a` runs the GPIO component suite and every applicable SoC case tagged `gpio_a`.

## UART

### What it does

UART sends and receives bytes as 8N1 frames: one start bit, eight data bits
least-significant bit first, one stop bit, on an idle-high wire. It holds one
received byte until software reads RX; the boot service uses it to receive
applications. Its internal `tx_request` level is high with no transmit frame in
progress, and `rx_request` is high while RX holds an unread byte; [DMA](dma.md)
uses them to pace one-byte transfers.

### Add it to your SoC manifest

Your SoC manifest installs UART as `[peripherals.uart]` for the boot service;
[DMA](dma.md#add-it-to-your-soc-manifest) adds its request routes to this block.

### Registers

Register effects need byte 0 enabled, except DIVIDER, which merges each enabled byte.

| Offset | Name | Access | What it does |
| --- | --- | --- | --- |
| `0x00` | TX | WO | Writing a byte in bits 7:0 sends it |
| `0x04` | RX | RO | Last received byte in bits 7:0; a byte-0 read consumes it |
| `0x08` | STATUS | RO/W1C | Transmitter, receiver and error state |
| `0x0c` | DIVIDER | RW | Peripheral clocks per bit, which sets the baud rate |
| `0x10` | IRQ_ENABLE | RW | Bit n lets IRQ_PENDING bit n raise the UART interrupt |
| `0x14` | IRQ_PENDING | RO/W1C | Events waiting for software |

**STATUS** (`0x08`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | TX_READY | 1 when no frame is being sent, so a TX write starts at once |
| 1 | RX_VALID | 1 while RX holds an unread byte; reading RX clears it |
| 2 | OVERRUN | The unread slot was full and the incoming byte was dropped. W1C |
| 3 | FRAME_ERROR | A stop bit sampled low, including on a dropped byte. W1C |

If the receiver detects an error on the same clock edge that software clears it
through STATUS or IRQ_PENDING, the error bit stays set.

**IRQ_ENABLE**, **IRQ_PENDING** (`0x10`, `0x14`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | RX_VALID | Same flag as STATUS.RX_VALID; reading RX clears it |
| 1 | TX_COMPLETE | Set when a frame's stop bit ends; W1C or a TX write clears it |
| 2 | OVERRUN | Same flag as STATUS.OVERRUN; W1C in either register |
| 3 | FRAME_ERROR | Same flag as STATUS.FRAME_ERROR; W1C in either register |

A TX write during a frame waits until that frame ends. DIVIDER resets to 868, about
115207 baud at 100 MHz; values below 8 are stored as 8. Configure DIVIDER while idle.
IRQ_PENDING records events whether or not IRQ_ENABLE is set.

### Use it from C

The boot service sets DIVIDER for 115200 baud from your system's peripheral clock
before it starts the application: 868 at 100 MHz. Replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_memory_map.h"

static void send(char c)
{
    while (!(PRISM_UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
    }
    PRISM_UART->tx = (uint8_t)c;
}

int main(void)
{
    const char *text = "Type to echo\r\n";
    while (*text) {
        send(*text++);
    }
    for (;;) {
        if (PRISM_UART->status & PRISM_UART_STATUS_RX_VALID_MASK) {
            send((char)PRISM_UART->rx);
        }
    }
}
```

Build and upload it as in [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink),
then open the serial monitor as in [Upload an application](uart_upload.md#1-upload-an-application).
Expect each character you type to return. The greeting can finish before the monitor opens.
The [DMA example](dma.md#use-it-from-c) sends a RAM buffer to TX without the CPU.

### Connect it to board pins

Your system manifest connects `uart_rx` and `uart_tx` to the J13 USB-UART.
A serial device on other pins connects its transmit output to the `uart_rx` pin and
its receive input to the `uart_tx` pin, with 3.3-V-compatible logic and a common
ground. The [Nexys Video reference manual](https://digilent.com/reference/_media/reference/programmable-logic/nexys-video/nexys-video_rm.pdf)
gives the board's I/O limits.

### Test it

```sh
make sim source/soc/peripherals/uart/component.toml
make sim configs/duo.toml CASE=uart_loader_25
```

Expect `PASS uart_tb` for TX-to-RX loopback, RX reads, overrun, framing errors and
interrupt clearing, then `PASS system_tb case=uart_loader_25` after two serial uploads
through the boot service with a 25-MHz CPU clock. `CASE=uart_loader_50` repeats it at 50 MHz.
`make sim configs/duo.toml COVERS=uart` runs the UART component suite and every applicable SoC case tagged `uart`.

## SPI

### What it does

SPI exchanges one 8-, 9- or 10-bit frame per DATA write with one device, most-significant
bit first, in SPI mode 0: SCK idles low, inputs are sampled on rising SCK edges and
outputs change on falling edges. It drives one active-low chip select. The same
register bank also runs [QSPI transfers](qspi.md) on four data lanes.

### Add it to your SoC manifest

Your SoC manifest installs SPI as `[peripherals.spi]`; its 60-byte bank includes the [QSPI registers](qspi.md#registers).

To pace a [DMA](dma.md) channel with DATA frames, add
`dma_requests = { tx = "spi_tx", rx = "spi_rx" }` to that block and install DMA
([request sources](dma.md#request-sources)). The TX request is high while BUSY is
clear; the RX request is high while RX_VALID is set and BUSY is clear.

### Registers

Control and acknowledge effects need byte 0 enabled; DIVIDER merges each enabled byte.

| Offset | Name | Access | What it does |
| --- | --- | --- | --- |
| `0x00` | DATA | RW | Write a frame to send it; read the frame received during the last exchange |
| `0x04` | STATUS | RO | Shows whether a transfer runs and whether DATA holds an unread frame |
| `0x08` | DIVIDER | RW | Peripheral clocks per SCK half-period, which sets the SCK rate |
| `0x0c` | CS_HOLD | RW | Bit 0 keeps chip select low between transfers |
| `0x10` | IRQ_ENABLE | RW | Bit n lets IRQ_PENDING bit n raise the SPI interrupt |
| `0x14` | IRQ_PENDING | RO/W1C | Completion events waiting for software |
| `0x18` | CONFIG | RW | Frame length for DATA exchanges |
| `0x1c` | Reserved | — | Accesses return a bus error |
| `0x20`–`0x38` | SEGMENT_*, CAPABILITIES | — | [QSPI registers](qspi.md#registers) |

**DATA** (`0x00`)

The low FRAME_BITS bits hold the outgoing or received frame, right-aligned. Transmission starts with its most significant bit.

A byte-0 write starts a frame; bits 9:8 are zero unless byte 1 is enabled.
A byte-0 read clears STATUS.RX_VALID; the frame stays readable afterward.

**STATUS** (`0x04`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | BUSY | 1 while a DATA frame or QSPI segment runs |
| 1 | RX_VALID | Set when a DATA frame completes; cleared by a DATA read or write |

**IRQ_ENABLE**, **IRQ_PENDING** (`0x10`, `0x14`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | COMPLETE | Same flag as STATUS.RX_VALID; W1C clears it |
| 1 | SEGMENT_COMPLETE | Set when a [QSPI segment](qspi.md#what-it-does) completes; W1C clears it |

**CONFIG** (`0x18`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 3:0 | FRAME_BITS | Bits per DATA frame: 8, 9 or 10; reset 8. Writing another value keeps the current length |

SCK runs at `f_peripheral / (2 * DIVIDER)`. DIVIDER resets to 2, and writing zero stores 1.
Chip select is low while a transfer runs or while CS_HOLD bit 0 is set.
DATA reads and writes wait while BUSY.

### Use it from C

Replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_clocks.h"
#include "prism_memory_map.h"

int main(void)
{
    PRISM_SPI->divider = (PRISM_SPI_CLOCK_HZ + 1999999u) / 2000000u; // SCK at most 1 MHz
    PRISM_SPI->config = 9;
    PRISM_SPI->data = 0x141;
    uint32_t received = PRISM_SPI->data;
    PRISM_GPIO_A->output = received == 0x141u;
    return 0;
}
```

For a loopback check, disconnect external devices from JA and jumper MOSI (contact 3)
to MISO (contact 4). Build and upload it as in
[Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink).
Expect LED 0 to light when the controller reads back all nine bits of `0x141`.

### Connect it to board pins

Your system manifest connects SCK, active-low CS, MOSI and MISO to Pmod JA contacts 1–4
and QSPI DQ0–DQ3 to contacts 7–10; DATA frames also drive DQ0. Its `[board.spi."mcu.spi"]`
entry sets `min_divider = 2`: keep firmware DIVIDER at 2 or more, so SCK stays at or below 25 MHz.
Use 3.3-V-compatible logic and a common ground.
[QSPI board pins](qspi.md#connect-it-to-board-pins) explains the entry's timing budget
and how to change it for another device.

### Test it

```sh
make sim source/soc/peripherals/spi/component.toml
make sim configs/duo.toml CASE=peripheral_spi
```

Expect `PASS spi_tb` after [spi_tb](../source/soc/peripherals/spi/tb/spi_tb.sv)
checks frame lengths, data, dividers, completion and segments, then
`PASS example examples/quad_read.c` for the [QSPI example](qspi.md#test-it) and a final
`PASS sim` line. Expect `PASS system_tb case=peripheral_spi` for segment registers,
data-lane directions and held CS through your SoC.
`make sim configs/duo.toml COVERS=spi` runs the SPI component suite and every applicable SoC case tagged `spi`.

## PWM

### What it does

PWM drives 32 output channels from four timers, eight channels per timer. Each
channel's duty sets how many timer ticks its output stays high in each period.
Timers 0–2 use 16-bit periods and prescalers; timer 3 uses a 32-bit period.
An UPDATE write applies a running timer's new period and duties together when
its current period ends.

### Add it to your SoC manifest

Your SoC manifest installs PWM as `[peripherals.pwm]`.

### Registers

Channel n belongs to timer n/8: channels 0–7 to timer 0, 8–15 to timer 1, 16–23 to
timer 2 and 24–31 to timer 3. Bit n of a channel mask refers to channel n; bit t of
a timer mask refers to timer t.

| Offset | Name | Access | What it does |
| --- | --- | --- | --- |
| `0x00` | CHANNEL_ENABLE | RW | Bit n turns channel n and its pad driver on |
| `0x04` | POLARITY | RW | Bit n inverts the waveform of enabled channel n |
| `0x08` | TIMER_ENABLE | RW | Bit t runs timer t |
| `0x0c` | UPDATE | WO | Bit t copies timer t's staged period, prescaler and duties for use |
| `0x10` | UPDATE_PENDING | RO | Bit t is 1 while timer t's copied values wait for its period to end |
| `0x14` | OUTPUT_VALUE | RO | Current level of each channel output |
| `0x18` | IRQ_ENABLE | RW | Bit t lets timer t's wrap event raise the PWM interrupt |
| `0x1c` | IRQ_PENDING | RO/W1C | Bit t is set each time timer t ends a period |
| `0x20`–`0x28` | TIMER0/1/2_CONFIG | RW | Staged prescaler and period of timers 0–2 |
| `0x2c` | TIMER3_PERIOD | RW | Staged period of timer 3, in peripheral clocks |
| `0x30`–`0x3c` | TIMER0_DUTY01/23/45/67 | RW | Staged duties of channels 0–7, two per word |
| `0x40`–`0x4c` | TIMER1_DUTY01/23/45/67 | RW | Staged duties of channels 8–15 |
| `0x50`–`0x5c` | TIMER2_DUTY01/23/45/67 | RW | Staged duties of channels 16–23 |
| `0x60`–`0x7c` | TIMER3_DUTY0..7 | RW | Staged duties of channels 24–31, one per word |

**TIMER0_CONFIG**–**TIMER2_CONFIG** (`0x20`–`0x28`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 15:0 | PRESCALER | The timer ticks once every PRESCALER + 1 peripheral clocks; reset 0 |
| 31:16 | PERIOD | Ticks per PWM period, 1–65535; reset 256 |

**TIMER0_DUTY01**–**TIMER2_DUTY67** (`0x30`–`0x5c`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 15:0 | DUTY0, DUTY2, DUTY4, DUTY6 | Ticks the lower-numbered channel of the pair stays high each period |
| 31:16 | DUTY1, DUTY3, DUTY5, DUTY7 | Ticks the higher-numbered channel stays high each period |

Timer 3 ticks every peripheral clock; TIMER3_PERIOD resets to 256, and each TIMER3_DUTYn
word holds one 32-bit duty. Duties reset to zero. DUTY counts high ticks before POLARITY.
Configuration and duty words read back staged values. Writes merge enabled bytes, so a
halfword store changes one duty of a pair. TIMER_ENABLE, UPDATE, IRQ_ENABLE and the
IRQ_PENDING W1C act only when byte 0 is enabled. Disabling a channel clears its output enable and releases a pad wired to `pwm_oe`.
Stopping its timer while the channel stays enabled drives the pad low on the next peripheral clock edge for either polarity.
IRQ_PENDING records wraps whether or not IRQ_ENABLE is set.

Narrow timers use `f_peripheral / ((PRESCALER + 1) * PERIOD)`; timer 3 uses `f_peripheral / PERIOD`.
DUTY=0 gives 0%; DUTY≥PERIOD gives 100%. Period must be nonzero when accepting UPDATE.
A running timer applies its copied values at wrap; a stopped timer applies them immediately.
Wait for UPDATE_PENDING to clear before submitting another UPDATE; an UPDATE naming a
timer with values still pending or a zero staged period returns a bus error and applies none of its bits.
Writes to UPDATE_PENDING or OUTPUT_VALUE return a bus error.
The channel outputs and OUTPUT_VALUE follow timer phase, enable and polarity changes
one peripheral clock later, so counter transitions cannot glitch the outputs.
Enable and polarity changes can truncate pulses; the pad enables follow CHANNEL_ENABLE
on write completion. Reset clears the channel outputs and pad enables asynchronously.

### Use it from C

Replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_clocks.h"
#include "prism_memory_map.h"

int main(void)
{
    const uint32_t period = PRISM_PWM_CLOCK_HZ / 20000u; // 20 kHz
    PRISM_PWM->timer_enable = 0;
    PRISM_PWM->timer0_config = period << 16;
    PRISM_PWM->timer0_duty01 = period / 4u; // Channel 0: 25% duty
    PRISM_PWM->update = 1u;
    PRISM_PWM->channel_enable = 1u;
    PRISM_PWM->timer_enable = 1u;
    return 0;
}
```

Build and upload it as in [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink).
Probe JB contact 1 with an oscilloscope or 3.3-V-compatible logic analyzer referenced to
JB ground (contact 5 or 11). Expect a 50-microsecond period with 12.5 microseconds high.

### Connect it to board pins

Your system manifest connects channels 0–7 to Pmod JB contacts 1–4 and 7–10, with `pwm_oe`
as each pad's enable, so a disabled channel releases its pad. See the
[Pmod contact map](fpga.md#pmod-contacts); [Change board pins](configuration.md#7-change-board-pins)
routes other channels.

### Test it

```sh
make sim source/soc/peripherals/pwm/component.toml
make sim configs/duo.toml CASE=peripheral_pwm
```

Expect `PASS pwm_tb` for registers, waveforms, updates and interrupts at two base
addresses, then `PASS system_tb case=peripheral_pwm` for channel 31 and the wrap
interrupt through your SoC.
`make sim configs/duo.toml COVERS=pwm` runs the PWM component suite and every applicable SoC case tagged `pwm`.
