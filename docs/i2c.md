# Read an I2C device

Add an I2C controller to your [SoC](glossary.md), read a sensor's ID register from C and connect the bus to Pmod JC.

## Before you start

- [Check your SoC and system manifests](nexys_video_quickstart.md#1-check-your-soc-and-system-manifests)
- [Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga)
- [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink)
- [Register conventions, names and interrupts](peripherals.md#register-conventions-names-and-interrupts)
- [Add a device](configuration.md#add-a-device)

## What it does

The controller drives an [I2C](https://www.nxp.com/docs/en/user-guide/UM10204.pdf)
bus: two wires, SCL for the clock and SDA for data, that several target devices
share. The controller pulls a line low or releases it, and pull-up resistors raise
a released line, so a target can also hold either line low. Each byte takes nine
SCL clocks: eight data bits, most significant first, then an acknowledge bit that
the receiver drives low (ACK) or leaves high (NACK).

Firmware runs a transaction as a series of commands, one byte each. START with
WRITE sends the start condition and then the byte `address7 << 1 | direction`, which
selects one target by its 7-bit address for a write (0) or a read (1). WRITE and READ move data bytes,
and STOP sends the stop condition that releases the bus. A target that holds SCL
low stretches the clock, and the controller waits for it. A missing acknowledge,
a timeout and a bus error each set an interrupt event. Make it the only controller
on its bus, and let one program at a time own a transaction from START to STOP.

## Add it to your SoC manifest

Append this block to `configs/duo.toml`:

```toml
[peripherals.i2c] # I2C controller on two open-drain pins.
component = "../source/soc/peripherals/i2c/component.toml"
connections = { scl_in = "i2c_scl_in", sda_in = "i2c_sda_in", scl_low = "i2c_scl_low", sda_low = "i2c_sda_low" }
```

The supplied map already reserves the `i2c` region and interrupt source, and its
`[exempt]` table has the entry a [watchdog](watchdog.md) needs when your SoC
installs one. [Add a device](configuration.md#add-a-device) explains the steps every device shares.

To pace a [DMA](dma.md) channel with the controller, also add
`dma_requests = { tx = "i2c_tx", rx = "i2c_rx" }` to the block and install DMA
([request sources](dma.md#request-sources)). The TX request is high while the
controller is idle and RX_DATA holds no unread byte; the RX request is high while
RX_DATA holds an unread byte.

```sh
make check configs/duo.toml
```

Expect `PASS check: …/configs/duo.toml`.

## Registers

DIVIDER and TIMEOUT merge the enabled bytes; other writes take effect only with byte 0 enabled.

| Offset | Name | Access | What it does |
| --- | --- | --- | --- |
| `0x00` | TX_DATA | RW | Holds the byte the next WRITE command sends |
| `0x04` | RX_DATA | RO | Returns the byte the last READ command received |
| `0x08` | COMMAND | WO | Starts one bus operation; reads return zero |
| `0x0c` | STATUS | RO | Shows controller progress and the sampled bus lines |
| `0x10` | DIVIDER | RW | Sets the SCL low and high times |
| `0x14` | TIMEOUT | RW | Sets the command deadline and the time allowed between bytes while ACTIVE |
| `0x18` | IRQ_ENABLE | RW | Chooses which IRQ_PENDING events raise the interrupt |
| `0x1c` | IRQ_PENDING | RO/W1C | Records finished commands and bus problems |

**TX_DATA** (`0x00`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 7:0 | VALUE | Byte sent MSB first; for a START, `address7 << 1 \| direction` with 1 for read |

WRITE copies TX_DATA when the command is accepted, so you can stage the next byte while the current one is on the wire.

**RX_DATA** (`0x04`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 7:0 | VALUE | Received byte; a read that enables byte 0 clears STATUS.RX_VALID |

**COMMAND** (`0x08`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | START | Sends START, or a repeated START while ACTIVE, then the WRITE byte |
| 1 | STOP | Sends STOP after the byte, or alone to end an ACTIVE transaction |
| 2 | WRITE | Sends TX_DATA and samples the target's acknowledge |
| 3 | READ | Receives one byte into RX_DATA and drives the acknowledge |
| 4 | NACK | With READ, releases SDA on the ninth clock to end a read |
| 5 | RECOVER | Emits nine SCL clocks and a STOP to free a stuck target |
| 6 | ABORT | Releases SCL and SDA at once and ends the transaction |
| 8 | LOAD | With bytes 1 and 2 enabled, copies DATA into TX_DATA when the command is accepted |
| 23:16 | DATA | Byte LOAD copies; WRITE sends it |

LOAD lets one store both supply and send a byte, so a DMA channel with 4-byte
units writes one COMMAND word per byte, such as `0x00ab0104` for WRITE with byte
`0xab`. ABORT ignores LOAD, and a refused command leaves TX_DATA unchanged.

The controller accepts these values and returns a bus error with no effect for any other:

| Command | Requires |
| --- | --- |
| WRITE, plus START and/or STOP | Idle; START or ACTIVE |
| READ, plus NACK and/or STOP | Idle, ACTIVE and RX_VALID clear |
| STOP alone | Idle and ACTIVE |
| RECOVER alone | Idle |
| ABORT alone | Any time, including while BUSY |

"Idle" means STATUS.BUSY is clear.

**STATUS** (`0x0c`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | BUSY | A command is running; set on acceptance, clear when it ends |
| 1 | ACTIVE | The controller owns the bus, from the START condition (RECOVER: from acceptance) until STOP, ABORT, timeout or BUS_ERROR |
| 2 | RX_VALID | RX_DATA holds an unread byte |
| 3 | LAST_NACK | The last WRITE's target left SDA high on the ninth clock; the next WRITE clears it |
| 4 | SCL | Synchronized SCL pad level |
| 5 | SDA | Synchronized SDA pad level |

SCL and SDA show the wire, which another device can hold low while the controller releases it.

**DIVIDER** (`0x10`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 15:0 | LOW_CYCLES | Peripheral clocks SCL stays low; also repeated-START setup and bus-free time before START and after STOP |
| 31:16 | HIGH_CYCLES | Peripheral clocks SCL stays high; also START hold and STOP setup time |

Writes merge the enabled bytes, then raise each field below 4 to 4. Reset is 500/500, which targets 100 kHz with a 100-MHz peripheral clock before synchronization overhead.
The high phase starts when the synchronized SCL reads high, so a target that stretches the clock lengthens the period.

**TIMEOUT** (`0x14`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 31:0 | CYCLES | Peripheral clocks per command (including stretching), also allowed for each gap while ACTIVE |

Writes merge the enabled bytes, then raise values below 16 to 16. Reset is 1,000,000 clocks, 10 ms at 100 MHz.

**IRQ_ENABLE**, **IRQ_PENDING** (`0x18`, `0x1c`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | DONE | Every command end: byte finished, STOP finished, ABORT, timeout or BUS_ERROR |
| 1 | NACK | A WRITE's ninth-clock sample of SDA is high |
| 2 | TIMEOUT | A command or software-gap deadline expires |
| 3 | BUS_ERROR | A transmitted one samples low, or SDA is low before a repeated START |
| 4 | ABORTED | ABORT is accepted |

IRQ_PENDING bits latch whether or not IRQ_ENABLE is set; IRQ_ENABLE only masks the interrupt output.

Clear old events before each command. Wait for BUSY to clear before another command;
IRQ_PENDING.NACK can be set before the STOP of the same command completes.
A byte that ends without STOP keeps ACTIVE set and holds SCL low until the next command.
That software gap has its own deadline: the captured TIMEOUT reloads when the byte ends.
A timeout, BUS_ERROR or ABORT releases both lines and clears ACTIVE.
ABORT sets DONE and ABORTED. Expiry sets DONE and TIMEOUT. Both preserve earlier pending bits
and any byte already published in RX_DATA. A READ can publish its byte before its STOP times out.
Before retrying a transaction you own, consume or discard that byte and clear the old events.
An event on the same clock edge as its W1C stays pending. A received byte wins over a same-edge RX_DATA read.
DIVIDER and TIMEOUT are captured at command acceptance; writes stage later commands.
Writes to RX_DATA or STATUS, a beat that enables no bytes or bytes of both words, a beat address that is not 8-byte aligned, and addresses outside the 32-byte bank return a bus error with no effect.

## Use it from C

Refresh the SDK so the application sees `PRISM_I2C` in `prism_memory_map.h`:

```sh
make sdk configs/system.toml OUTPUT_DIR=local/blink
```

Expect `SDK: …/local/blink (base, rv32imac_zicsr_zifencei)`. The refresh keeps your `main.c`.

The example reads the ADXL345 device ID. On a 3.3-V breakout, connect CS to its I/O supply
and SDO/ALT ADDRESS to ground for I2C address `0x53`. Register `0x00` returns `0xe5`.
For another target, check its register-read sequence, address and index.
See the [ADXL345 datasheet, I²C and DEVID](https://www.analog.com/media/en/technical-documentation/data-sheets/ADXL345.pdf).

Give this program exclusive access from reset.
Choose TIMEOUT to cover both the slowest command and the longest delay before software issues
the next command, including interrupt handling. If the gap expires, a continuation that
requires ACTIVE can raise a bus error.

Replace `local/blink/main.c` with:

```c
#include <stdbool.h>
#include <stdint.h>
#include "prism_clocks.h"
#include "prism_memory_map.h"
#include "riscv.h"

volatile uint32_t result;
static bool command(uint32_t value)
{
    PRISM_I2C->irq_pending = 31u; // All five event bits
    fence();
    PRISM_I2C->command = value;
    fence();
    for (uint32_t polls = 0; polls < 2000000u; ++polls) {
        if (!(PRISM_I2C->status & PRISM_I2C_STATUS_BUSY_MASK)) {
            uint32_t events = PRISM_I2C->irq_pending;
            return events == PRISM_I2C_IRQ_PENDING_DONE_MASK;
        }
    }
    return false;
}
int main(void)
{
    const uint32_t half_period = PRISM_I2C_CLOCK_HZ / 200000u; // Nominal 100 kHz SCL
    PRISM_GPIO_A->output = 0;
    PRISM_I2C->command = PRISM_I2C_COMMAND_ABORT_MASK;
    fence();
    (void)PRISM_I2C->rx_data;
    PRISM_I2C->irq_enable = 0;
    PRISM_I2C->divider = (half_period << 16) | half_period;
    PRISM_I2C->timeout = PRISM_I2C_CLOCK_HZ / 100u; // 10 ms
    PRISM_I2C->tx_data = 0x53u << 1; // Target address 0x53, write direction
    if (!command(PRISM_I2C_COMMAND_START_MASK | PRISM_I2C_COMMAND_WRITE_MASK)) {
        goto failed;
    }
    PRISM_I2C->tx_data = 0x00u; // ADXL345 DEVID register
    if (!command(PRISM_I2C_COMMAND_WRITE_MASK)) {
        goto failed;
    }
    PRISM_I2C->tx_data = (0x53u << 1) | 1u; // Target address, read direction
    if (!command(PRISM_I2C_COMMAND_START_MASK | PRISM_I2C_COMMAND_WRITE_MASK)) {
        goto failed;
    }
    if (!command(PRISM_I2C_COMMAND_READ_MASK | PRISM_I2C_COMMAND_NACK_MASK | PRISM_I2C_COMMAND_STOP_MASK)) {
        goto failed;
    }
    result = PRISM_I2C->rx_data;
    PRISM_GPIO_A->output = 0x80u | (result & 0x7fu);
    return 0;
failed:
    PRISM_I2C->command = PRISM_I2C_COMMAND_ABORT_MASK;
    fence();
    (void)PRISM_I2C->rx_data; // Discard a byte received before a failed STOP.
    result = UINT32_MAX;
    PRISM_GPIO_A->output = 1u;
    return 1;
}
```

Build it:

```sh
make -C local/blink
```

Wire, build and program the hardware as [Connect it to board pins](#connect-it-to-board-pins) describes.
Then press CPU_RESETN and upload as in [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink):

```sh
make -C local/blink upload PORT=/dev/serial/by-id/YOUR_DEVICE
```

Expect LED 7 to light on success. LEDs 6–0 show the low seven bits of the byte saved in `result`.
For the ADXL345, LEDs 7, 6, 5, 2 and 0 light.
On failure only LED 0 lights. A longer read ACKs intermediate bytes and NACKs the last.
The polling bound counts software iterations. TIMEOUT counts peripheral clocks.

For multi-byte reads with retry handling, call `prism_i2c_read_reg` from the
SDK's [I2C driver](firmware.md#peripheral-drivers), or start from the
[register-read helper](../source/soc/peripherals/i2c/examples/register_read.c).
After a failed transfer it issues ABORT and discards any received byte, so you
can call it again at once. It fails without a bus operation while the controller
is BUSY, ACTIVE or holds an unread byte; its `prism_i2c_init_100mhz` clears that state.
If a target holds SDA low, issue RECOVER alone and check for DONE without TIMEOUT
before starting another transaction.
To handle events from an interrupt instead of polling, define `i2c_irq_handler`
and set the enables that [Interrupts](peripherals.md#interrupts) lists; the
handler clears the IRQ_PENDING bits it reads.

## Connect it to board pins

Add these lines under `[board.pins]` in `configs/system.toml`:

```toml
scl = { resource = "jc", bit = 0, input = "mcu.i2c_scl_in", drive_low = "mcu.i2c_scl_low" }
sda = { resource = "jc", bit = 1, input = "mcu.i2c_sda_in", drive_low = "mcu.i2c_sda_low" }
```

Rebuild and program as in [Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga):

```sh
make check configs/system.toml
make bitstream configs/system.toml
make program configs/system.toml
```

Expect `PASS check: …/configs/system.toml`, a bitstream that meets timing, and the `PROGRAMMED:` line.
SCL is on Pmod JC contact 1 and SDA on contact 2; each `drive_low` entry pulls its pad
to zero or releases it, so a target can stretch SCL. I2C uses JC signals 0 and 1;
the [peripheral tutorial](integration.md#7-connect-the-board-pin-and-upload) uses
JC signal 2, so it fits beside it. A GPIO bank moved to JC uses all eight signals
and leaves none for I2C ([pin rules](fpga.md#4-connect-signals-to-board-pins)).
Power a 3.3-V breakout from JC contact 6 and join its ground to contact 5
([Pmod contacts](fpga.md#pmod-contacts)).
Provide a pull-up to 3.3 V on each line, counting pull-ups already fitted to the breakout;
the platform leaves internal pull-ups off.
For example, 4.7 kΩ suits a short, low-capacitance bus at 100 kHz; choose values
from the target's sink-current and rise-time limits. Use one controller per bus.

## Test it

```sh
make sim source/soc/peripherals/i2c/component.toml
make sim configs/duo.toml CASE=peripheral_i2c
```

Expect the component suite to end with a `PASS sim` line, then `PASS system_tb case=peripheral_i2c`
from the SoC case, which checks the registers, pins and interrupt inside the complete SoC.
The component suite also compiles the
[register-read helper](../source/soc/peripherals/i2c/examples/register_read.c) with the
compiler that `CROSS_COMPILE` selects and prints `PASS example examples/register_read.c`.
The benches model pull-ups with zero rise time, so size the board's pull-ups as [Connect it to board pins](#connect-it-to-board-pins) describes.
`make sim configs/duo.toml COVERS=i2c` runs the I2C component suite and every applicable SoC case tagged `i2c`.
