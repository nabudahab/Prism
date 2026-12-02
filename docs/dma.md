# Copy RAM and send UART data with DMA

Add DMA to your [SoC](glossary.md), copy a RAM buffer and transmit bytes through UART from C.

## Before you start

- [Set CROSS_COMPILE](getting-started.md#3-set-cross_compile)
- [Check your SoC and system manifests](nexys_video_quickstart.md#1-check-your-soc-and-system-manifests)
- [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink)
- [Register conventions, names and interrupts](peripherals.md#register-conventions-names-and-interrupts)
- [Add a device](configuration.md#add-a-device)
- [UART](peripherals.md#uart)
- [Bus masters and cache coherence](memory.md#bus-masters-and-cache-coherence)

## What it does

DMA has two identical channels sharing one bus master port. Each channel copies
units of 1, 2, 4 or 8 bytes. One unit is one source read followed by one destination
write. Channels take turns between units when both can run. Keep a buffer address
incrementing and a peripheral register address constant.

A request line is a wire from a peripheral saying it is ready to take or supply
one unit. CONTROL.REQUEST selects that wire, and DMA waits for it before each
unit. REQUEST zero moves units back to back.
Pace UART TX with its request line to leave the shared fabric available while
the transmitter is busy.

The `atomic_snoop` [fabric](glossary.md) keeps RAM transfers
coherent with the data caches. Follow the [buffer handoff and instruction-cache
rules](memory.md#bus-masters-and-cache-coherence) when sharing data or loading code.

## Add it to your SoC manifest

Your SoC manifest uses the `atomic_snoop` fabric, which supplies the bus master port DMA needs;
`make check` rejects DMA on the direct fabric of `configs/base.toml`.

In `configs/duo.toml`, add this line inside the UART's `[peripherals.uart]` block:

```toml
dma_requests = { tx = "uart_tx", rx = "uart_rx" }
```

Append the DMA block:

```toml
[peripherals.dma] # Two-channel DMA controller.
component = "../source/soc/peripherals/dma/component.toml"
connections = {}
```

The supplied map already reserves the `dma` region and interrupt source. It also
assigns `uart_tx = 1` and `uart_rx = 2` under `[dma_requests]`; the generated
header names them `PRISM_DMA_REQUEST_UART_TX` and `PRISM_DMA_REQUEST_UART_RX`.
Bind each line to one output from an installed peripheral; a route also requires
an installed DMA controller. Keep the interrupt controller for the DMA's
interrupt. DMA always resets with the fabric, so a [watchdog](watchdog.md) needs
no `[exempt]` entry for it. [Add a device](configuration.md#add-a-device) explains
the steps every device shares.

```sh
make check configs/duo.toml
make lint configs/duo.toml
```

Expect `PASS check: …/configs/duo.toml`, then lint finishing without errors.
After hardware edits, follow the [rebuild table](configuration.md#after-a-hardware-change).

## Registers

Offsets are relative to `PRISM_DMA_BASE`. The software interface is
`prism_dma32_registers_v2`.

| Offset | Name | Access | Meaning |
| --- | --- | --- | --- |
| `0x00` | CHANNEL0_SOURCE | RW | Address of next unit's read |
| `0x04` | CHANNEL0_DESTINATION | RW | Address of next unit's write |
| `0x08` | CHANNEL0_COUNT | RW | Units left |
| `0x0c` | CHANNEL0_CONTROL | RW | ENABLE[0], SIZE[2:1], SOURCE_INCREMENT[3], DESTINATION_INCREMENT[4], REQUEST[12:8] |
| `0x10` | CHANNEL0_STATUS | RO/W1C | BUSY[0] RO; DONE[1], READ_ERROR[2], WRITE_ERROR[3], CONFIGURATION_ERROR[4] W1C |
| `0x20` | CHANNEL1_SOURCE | RW | As channel 0 |
| `0x24` | CHANNEL1_DESTINATION | RW | As channel 0 |
| `0x28` | CHANNEL1_COUNT | RW | As channel 0 |
| `0x2c` | CHANNEL1_CONTROL | RW | As channel 0 |
| `0x30` | CHANNEL1_STATUS | RO/W1C | As channel 0 |
| `0x40` | IRQ_ENABLE | RW | CHANNEL[1:0]: enable each channel's interrupt |
| `0x44` | IRQ_PENDING | RO | CHANNEL[1:0]: channel holds DONE or an error |

A unit contains `1 << SIZE` bytes. Align both addresses to that size. Write SOURCE,
DESTINATION and COUNT, then write CONTROL with ENABLE set to start. A start clears
the channel's DONE and error flags. Misaligned addresses or an unconnected REQUEST set
CONFIGURATION_ERROR and leave ENABLE clear. A valid start with COUNT zero sets
DONE immediately.

Each successful destination write decrements COUNT and advances each address
whose increment bit is set. Reaching zero sets DONE and clears ENABLE. A failed
source read sets READ_ERROR; a failed destination write sets WRITE_ERROR. A beat
also fails when memory rejects a data cache's modified copy of the line it touches
([memory errors](memory.md#memory-errors)). Either
error clears ENABLE and leaves the addresses and COUNT naming the failed unit.
A failed write follows a successful read, so retrying a side-effecting source can
consume another unit. Completed units stay transferred.

BUSY stays set while ENABLE is set or a unit is in flight. While BUSY is set,
writes to SOURCE, DESTINATION and COUNT are ignored; a CONTROL write can only
clear ENABLE. To stop, write CONTROL with ENABLE clear and wait for BUSY to clear.
An accepted stop takes priority over starting a unit on the same edge.
A unit already in flight finishes before the channel stops.

Clear a channel's DONE and error flags through its STATUS register. IRQ_PENDING
reflects those flags even with IRQ_ENABLE clear; writes to IRQ_PENDING are ignored.
The IRQ output is high while an enabled channel has a pending flag. In
`dma_irq_handler`, clear the channel's flags through its STATUS register before
returning; the boot service completes the claim after the handler returns
([interrupt callbacks](firmware.md#interrupt-callbacks)).

Writes merge enabled bytes. ENABLE, W1C flags and IRQ_ENABLE need byte 0 enabled.
An access with no enabled bytes, spanning two words or outside the register table
completes with a bus error and has no register effect. Reset clears every register,
stops both channels and clears the interrupt. A
[watchdog reset](watchdog.md#what-a-watchdog-reset-keeps) resets DMA too; inspect
shared buffers and reinitialize DMA before starting another command, because
operations a target already accepted keep their effects.

## Use it from C

Create or refresh your application with the addresses and register fields from your SoC manifest:

```sh
make sdk configs/duo.toml OUTPUT_DIR=local/blink
```

Expect `SDK: …/local/blink (base, rv32imac_zicsr_zifencei)`; the refreshed SDK includes the DMA bindings.
Replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_memory_map.h"

static volatile uint32_t source[16] __attribute__((aligned(16)));
static volatile uint32_t destination[16] __attribute__((aligned(16)));
static const char success[] = "DMA_PASS\n";
static const char failure[] = "DMA_FAIL\n";

// Wait for channel 0 to stop, clear its flags and report whether every unit
// transferred: the final STATUS holds DONE and no error.
static int finish_channel0(void)
{
    uint32_t status;
    do {
        status = PRISM_DMA->channel0_status;
    } while (status & PRISM_DMA_CHANNEL0_STATUS_BUSY_MASK);
    PRISM_DMA->channel0_status = status;
    return status == PRISM_DMA_CHANNEL0_STATUS_DONE_MASK;
}

int main(void)
{
    uint32_t errors = 0;
    const char *message;

    PRISM_DMA->irq_enable = 0;
    for (uint32_t i = 0; i < 16u; i++) {
        source[i] = 0x12340000u + i;
        destination[i] = 0;
    }

    PRISM_DMA->channel0_source = (uint32_t)(uintptr_t)source;
    PRISM_DMA->channel0_destination = (uint32_t)(uintptr_t)destination;
    PRISM_DMA->channel0_count = 16;
    PRISM_DMA->channel0_control = PRISM_DMA_CHANNEL0_CONTROL_ENABLE_MASK |
        (2u << PRISM_DMA_CHANNEL0_CONTROL_SIZE_SHIFT) |
        PRISM_DMA_CHANNEL0_CONTROL_SOURCE_INCREMENT_MASK |
        PRISM_DMA_CHANNEL0_CONTROL_DESTINATION_INCREMENT_MASK;
    errors += !finish_channel0();
    for (uint32_t i = 0; i < 16u; i++) {
        errors += destination[i] != source[i];
    }

    message = errors ? failure : success;
    PRISM_DMA->channel0_source = (uint32_t)(uintptr_t)message;
    PRISM_DMA->channel0_destination = (uint32_t)(uintptr_t)&PRISM_UART->tx;
    PRISM_DMA->channel0_count = sizeof success - 1u;
    PRISM_DMA->channel0_control = PRISM_DMA_CHANNEL0_CONTROL_ENABLE_MASK |
        PRISM_DMA_CHANNEL0_CONTROL_SOURCE_INCREMENT_MASK |
        (PRISM_DMA_REQUEST_UART_TX << PRISM_DMA_CHANNEL0_CONTROL_REQUEST_SHIFT);
    if (!finish_channel0()) {
        return 1;
    }
    while (!(PRISM_UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
    }
    return errors != 0;
}
```

The first transfer copies sixteen four-byte units. The second uses one-byte units
and the UART TX request; the destination stays at TX while the source advances.
DMA completion means the UART accepts the last byte. Waiting for TX_READY also
waits for its frame to finish. `main` returns nonzero when either transfer
ends with an error or the copy differs. Volatile buffers make the CPU reload
the copied data; use the [coherence rules](memory.md#bus-masters-and-cache-coherence)
for ordering.

Build and run the application:

```sh
make -C local/blink
make sim configs/duo.toml APP=local/blink/.pio/build/prism/firmware.elf EXPECT=DMA_PASS
```

Expect `firmware.elf` and `firmware.bin` in `local/blink/.pio/build/prism`,
then `PASS: application UART EXPECT matched`. The expected text is sent by DMA
after the CPU checks the RAM copy.

## Connect it to board pins

DMA has no board pins; its register, master, request and interrupt connections are
internal, and UART keeps its supplied J13 route. Rebuild and program the FPGA, so the
board matches the refreshed SDK, then upload the application and monitor its UART
output, replacing `YOUR_DEVICE` with J13's port
([Upload an application](uart_upload.md#1-upload-an-application)):

```sh
make check configs/system.toml
make bitstream configs/system.toml EFFORT=high
make program configs/system.toml
make upload configs/system.toml APP=local/blink/.pio/build/prism/firmware.elf PORT=/dev/serial/by-id/YOUR_DEVICE MONITOR=1
```

Press CPU_RESETN before the upload command. Expect `PASS check: …/configs/system.toml`,
a bitstream that meets timing and the `PROGRAMMED:` line, then
`Uploaded and CRC-verified N bytes; application is starting.` and `DMA_PASS`.
Press Ctrl-C to close the monitor.

## Test it

Run the component, fabric and SoC checks:

```sh
make sim source/soc/peripherals/dma/component.toml
make sim source/memory_fabrics/atomic_snoop/fabric.toml
make sim configs/duo.toml CASE=peripheral_dma
make sim configs/duo.toml CASE=dma_workload_ram1_async0
```

Expect `PASS dma_tb` and `PASS atomic_snoop_bus_tb`, each followed by a `PASS sim` line,
then `PASS system_tb case=peripheral_dma`, which checks the registers, completion and
error flags and the DMA interrupt through your SoC. Expect
`PASS system_tb case=dma_workload_ram1_async0` last. That workload reports seven rows,
each a `BENCH` row with `errors=0` on your two
[harts](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts);
a one-hart SoC prints `SKIP` for `peer_dirty_copy` and `partial_line`. The
[SoC cases](test-catalog.md#soc-cases) list the other RAM-latency and clock-crossing
variants and their prerequisites.
`make sim configs/duo.toml COVERS=dma` runs the DMA component suite and every applicable SoC case tagged `dma`.
