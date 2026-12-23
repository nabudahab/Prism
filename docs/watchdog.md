# Configure and service the watchdog

Add a watchdog to your [SoC](glossary.md), feed it from C, and watch it reset the SoC or interrupt when the application stops feeding it.

## Before you start

- [Check your SoC and system manifests](nexys_video_quickstart.md#1-check-your-soc-and-system-manifests)
- [Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga)
- [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink)
- [Register conventions, names and interrupts](peripherals.md#register-conventions-names-and-interrupts)
- [Add a device](configuration.md#add-a-device)

## What it does

A watchdog catches an application that stops making progress. It counts down
from TIMEOUT, and the application must write a key to FEED, which restarts the
count, before the count reaches zero. When the count reaches PRETIMEOUT, the
watchdog records a warning event; at zero it records an expiry event. With
CONTROL.RESET_ENABLE set, expiry also resets its SoC, and the
[boot service](glossary.md) then restarts the application that RAM still holds.
EXEMPT bits keep chosen devices' state through that reset. The watchdog counts
peripheral clocks; a stopped peripheral clock also stops it.

## Add it to your SoC manifest

Append this block to `configs/duo.toml`:

```toml
[peripherals.watchdog] # Countdown that interrupts or resets the SoC.
component = "../source/soc/peripherals/watchdog/component.toml"
connections = { reset_request = "watchdog_reset_request" }
```

The supplied map already reserves the `watchdog` region and interrupt source.
With a watchdog installed, every device it can preserve needs an entry in the map's
`[exempt]` table. The supplied map has one for each supplied device, so your SoC
needs no map edit; for a device you add, `make check` stops and prints the line to
add, as [Add a device](configuration.md#add-a-device) step 4 shows.

```sh
make check configs/duo.toml
```

Expect `PASS check: …/configs/duo.toml`.
The SoC feeds `reset_request` to its own reset sequencer, so your system manifest needs no edit.
Rebuild and program as in [Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga):

```sh
make check configs/system.toml
make bitstream configs/system.toml
make program configs/system.toml
```

Expect `PASS check: …/configs/system.toml`, a bitstream that meets timing, and the `PROGRAMMED:` line.

## Registers

| Offset | Name | Access | What it does |
| --- | --- | --- | --- |
| `0x00` | CONTROL | RW | Starts or stops the countdown and chooses whether expiry resets the SoC |
| `0x04` | TIMEOUT | RW | Sets the countdown length in peripheral clocks |
| `0x08` | PRETIMEOUT | RW | Sets when the early-warning interrupt fires |
| `0x0c` | COUNT | RO | Shows the clocks left before expiry |
| `0x10` | FEED | WO | Restarts the countdown when written with the key |
| `0x14` | STATUS | RO | Shows whether the countdown runs and whether it expired |
| `0x18` | IRQ_ENABLE | RW | Selects which events raise the interrupt |
| `0x1c` | IRQ_PENDING | RO/W1C | Records warning and expiry events |
| `0x20` | RESET_CAUSE | RO/W1C | Records that a watchdog reset happened |
| `0x24 + 4n` | EXEMPTn | RW | Selects blocks that keep their state across a watchdog reset |

**CONTROL** (`0x00`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | ENABLE | Writing 1 while stopped loads TIMEOUT into COUNT and starts counting. Writing 0 stops counting and zeroes COUNT. Reads 0 after expiry |
| 1 | RESET_ENABLE | 1: expiry requests a reset of the SoC. 0: expiry only stops the countdown and raises its event |

**TIMEOUT**, **PRETIMEOUT** (`0x04`, `0x08`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 31:0 | TICKS | TIMEOUT: clocks from start or feed to expiry; nonzero, reset 1. PRETIMEOUT: the COUNT value at which the warning event fires; 0 disables the warning, reset 0 |

**FEED** (`0x10`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 31:0 | KEY | Write `0x51f15eed` with all four bytes enabled to reload COUNT from TIMEOUT |

**STATUS** (`0x14`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | ACTIVE | 1 while the countdown runs; reads the same as CONTROL.ENABLE |
| 1 | EXPIRED | Set when COUNT reaches zero; cleared by reset or an interrupt-only rearm |

**IRQ_ENABLE**, **IRQ_PENDING** (`0x18`, `0x1c`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | PRETIMEOUT | Set when COUNT counts down to PRETIMEOUT |
| 1 | EXPIRY | Set when COUNT reaches zero |

**RESET_CAUSE** (`0x20`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | WATCHDOG | Set by a watchdog reset request; cleared by W1C or board/power-on reset |

**EXEMPTn** (`0x24 + 4n`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 31:0 | BLOCKS | Bit b of EXEMPTn is exempt bit 32n + b; 1 keeps that block's state across a watchdog reset |

CONTROL, IRQ_ENABLE, IRQ_PENDING and RESET_CAUSE act only when byte 0 is written;
TIMEOUT, PRETIMEOUT and EXEMPTn merge the enabled bytes. Writes to COUNT or STATUS return a bus error.

### Countdown, feed and events

Expiry follows TIMEOUT rising peripheral-clock edges after the enable or feed write completes.
Disable before changing thresholds: TIMEOUT and PRETIMEOUT writes return a bus error while ACTIVE is set,
and a TIMEOUT write that would store zero returns a bus error. PRETIMEOUT must be below TIMEOUT when enabling.
Writing ENABLE=1 while ACTIVE keeps the current countdown. That write still stores
RESET_ENABLE from bit 1, so repeat `ENABLE | RESET_ENABLE` to keep a resetting watchdog armed.
FEED reloads an active timer. Writes with another value, without all four bytes enabled,
or while the timer is stopped and not expired return a bus error; a rejected feed leaves the deadline running.
A successful feed or disable wins a simultaneous deadline. Events win W1C.
Feed preserves pending events. IRQ_ENABLE.EXPIRY gates the expiry interrupt independently
of CONTROL.RESET_ENABLE. With RESET_ENABLE clear, expiry stops counting and sets STATUS.EXPIRED and
IRQ_PENDING.EXPIRY while the SoC continues running. An ENABLE 0-to-1 write or a
valid FEED clears EXPIRED, reloads TIMEOUT and restarts counting. Both preserve
IRQ_PENDING.EXPIRY until its W1C. Keep RESET_ENABLE clear when rearming;
a rearm that sets RESET_ENABLE returns a bus error.
With RESET_ENABLE set, the reset clears the counting part and its pending events.
RESET_CAUSE.WATCHDOG survives that reset. A simultaneous reset request wins W1C.
Expiry samples RESET_ENABLE and EXEMPT before register updates on that edge.

### What a watchdog reset keeps

EXEMPT words survive watchdog resets and clear on board/power-on reset.
The array has at least EXEMPT0; its length comes from the highest
bit in the memory map's [exempt table](memory.md#watchdog-reset-exemptions).
The machine timer and each other eligible device have separate bits; the SDK names each
bit `PRISM_WATCHDOG_EXEMPT_<NAME>` after the device name and supplies
`PRISM_WATCHDOG_EXEMPT_WORD(bit)` and `PRISM_WATCHDOG_EXEMPT_MASK(bit)`. Bits of uninstalled blocks read zero and ignore writes.
The watchdog snapshots the words when it requests the reset. The CPU tiles, caches, fabric,
MMIO transport, interrupt controller, bus masters such as DMA and the watchdog's counting part always reset.

After a watchdog reset, RAM keeps the uploaded application. The boot service checks its header,
clears BSS and restarts it; the application's startup code restores `.data` from the uploaded image.
An invalid header leaves the boot service waiting for an upload. Dirty data-cache lines are lost.
Restore the interrupt controller's enables after the restart.
An exempt device keeps its configuration and can finish an MMIO operation that the reset
interrupted; inspect its state before retrying that operation
([MMIO reset rule](interfaces.md#mmio-and-clock-crossing)).

## Use it from C

Refresh the SDK so the application sees `PRISM_WATCHDOG` in `prism_memory_map.h`:

```sh
make sdk configs/system.toml OUTPUT_DIR=local/blink
```

Expect `SDK: …/local/blink (base, rv32imac_zicsr_zifencei)`. The refresh keeps your `main.c`.

This example sets GPIO A's EXEMPT bit, so GPIO A keeps its OUTPUT through a
watchdog reset, and the LEDs count the resets in binary. Replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_clocks.h"
#include "prism_memory_map.h"

int main(void)
{
    PRISM_WATCHDOG->control = 0;
    if (PRISM_WATCHDOG->reset_cause & PRISM_WATCHDOG_RESET_CAUSE_WATCHDOG_MASK) {
        // Exempt GPIO A kept OUTPUT through the watchdog reset: count this one.
        PRISM_GPIO_A->output = PRISM_GPIO_A->output + 1u;
        PRISM_WATCHDOG->reset_cause = PRISM_WATCHDOG_RESET_CAUSE_WATCHDOG_MASK;
    }
    else {
        PRISM_GPIO_A->output = 0;
    }
    PRISM_GPIO_A->output_enable = 0xffu;
    PRISM_WATCHDOG->timeout = PRISM_WATCHDOG_CLOCK_HZ; // One second
    PRISM_WATCHDOG->pretimeout = PRISM_WATCHDOG_CLOCK_HZ / 10u; // Warning 0.1 s before expiry
    PRISM_WATCHDOG->irq_pending = 3u; // Clear warning and expiry events
    PRISM_WATCHDOG->irq_enable = 0;
    // Keep GPIO A's registers through a watchdog reset.
    PRISM_WATCHDOG->exempt[PRISM_WATCHDOG_EXEMPT_WORD(PRISM_WATCHDOG_EXEMPT_GPIO_A)] =
        PRISM_WATCHDOG_EXEMPT_MASK(PRISM_WATCHDOG_EXEMPT_GPIO_A);
    PRISM_WATCHDOG->control = PRISM_WATCHDOG_CONTROL_ENABLE_MASK |
        PRISM_WATCHDOG_CONTROL_RESET_ENABLE_MASK;
    for (;;) {
        PRISM_WATCHDOG->feed = UINT32_C(0x51f15eed);
    }
}
```

Build it, press CPU_RESETN and upload as in [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink):

```sh
make -C local/blink
make -C local/blink upload PORT=/dev/serial/by-id/YOUR_DEVICE
```

Expect the LEDs to stay off while the loop feeds the watchdog. In an application, feed after supervised work completes.
To see a watchdog reset, delete the FEED line from the loop, then build and upload again.
Expect LED 0 to light one second after the upload: expiry resets the SoC, the boot service
restarts the application, and the application finds RESET_CAUSE.WATCHDOG set and adds one
to GPIO A's OUTPUT. Without FEED it resets again each second, so the LEDs count up in binary.
CPU_RESETN resets the board, which clears EXEMPT and GPIO A, so the count starts again after an upload.

For interrupt-only operation, replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_clocks.h"
#include "prism_memory_map.h"

int main(void)
{
    PRISM_WATCHDOG->control = 0;
    PRISM_GPIO_A->output = 0;
    PRISM_WATCHDOG->timeout = PRISM_WATCHDOG_CLOCK_HZ; // One second
    PRISM_WATCHDOG->pretimeout = 0;
    PRISM_WATCHDOG->irq_pending = PRISM_WATCHDOG_IRQ_PENDING_EXPIRY_MASK;
    PRISM_WATCHDOG->irq_enable = PRISM_WATCHDOG_IRQ_ENABLE_EXPIRY_MASK;
    PRISM_WATCHDOG->control = PRISM_WATCHDOG_CONTROL_ENABLE_MASK;
    for (;;) {
        if (PRISM_WATCHDOG->irq_pending & PRISM_WATCHDOG_IRQ_PENDING_EXPIRY_MASK) {
            // Service the expired interval before allowing another one.
            PRISM_WATCHDOG->irq_pending = PRISM_WATCHDOG_IRQ_PENDING_EXPIRY_MASK;
            PRISM_WATCHDOG->feed = UINT32_C(0x51f15eed);
            PRISM_GPIO_A->toggle = 1u; // LED 0 changes at each expiry
        }
    }
}
```

Build and upload it with the same two commands. Expect LED 0 to change state each second
without a SoC reset. This example polls the pending bit. To service expiry from an interrupt,
set the enables that [Interrupts](peripherals.md#interrupts) lists, using
`PRISM_IRQ_WATCHDOG_MASK`, and perform the same W1C and FEED stores in
`watchdog_irq_handler`; the boot service completes the claim after it returns
([interrupt callbacks](firmware.md#interrupt-callbacks)).

## Connect it to board pins

The watchdog uses no board pins; the bitstream from [Add it to your SoC manifest](#add-it-to-your-soc-manifest) is complete.
Only the SoC containing the expired watchdog resets, even when SoCs share clocks.
Follow [the system reset rule](architecture.md#4-connect-clocks-and-reset) for clock and RAM obligations.

## Test it

```sh
make sim source/soc/peripherals/watchdog/component.toml
make sim configs/duo.toml CASE=peripheral_watchdog
make sim configs/duo.toml CASE=watchdog_exempt
```

Expect the component suite to end with a `PASS sim` line, then `PASS system_tb case=peripheral_watchdog`
(feed, warning and reset inside the complete SoC) and `PASS system_tb case=watchdog_exempt`
(exempt GPIO, UART and timer state across a watchdog reset).
`make sim configs/duo.toml COVERS=watchdog` runs the watchdog component suite and every applicable SoC case tagged `watchdog`.
The application-restart case, `watchdog_restart`, needs a SoC with one
[hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts)
and a watchdog, so it does not run on your two-hart SoC.
