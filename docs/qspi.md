# Compose SPI and quad transfers

Read a quad-SPI flash from C with the SPI controller in your [SoC](glossary.md), by composing transmit, receive and dummy-clock segments.

## Before you start

- [Check your SoC and system manifests](nexys_video_quickstart.md#1-check-your-soc-and-system-manifests)
- [Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga)
- [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink)
- [Register conventions, names and interrupts](peripherals.md#register-conventions-names-and-interrupts)
- [SPI](peripherals.md#spi)

## What it does

Quad SPI (QSPI) moves four bits per SCK clock on four data lanes, DQ0–DQ3, where
plain SPI moves one bit per clock on each wire. The [SPI controller](peripherals.md#spi)
runs a QSPI transaction as a series of segments. A segment is one burst in one
direction: transmit up to 32 bits, receive up to 32 bits, or send dummy clocks,
which carry no data and give the flash time to fetch it. Each transmit or receive
segment uses one lane or all four. CS_HOLD keeps chip select low across segments,
so a series of segments forms one flash command. Firmware supplies the device's
opcode, address, mode bits, dummy clocks and quad-enable procedure.

## Add it to your SoC manifest

Your SoC manifest already installs `[peripherals.spi]` with its quad data lanes; no edit is needed.

## Registers

The [SPI registers](peripherals.md#spi) at offsets `0x00`–`0x18` also control segment timing and chip select.
Their IRQ_ENABLE and IRQ_PENDING bit 1, SEGMENT_COMPLETE, signals segment completion.
Writes to segment registers merge the enabled bytes, except that SEGMENT_CONFIG and
SEGMENT_COMMAND need byte 0 and SEGMENT_LENGTH takes only bytes 0 and 1.

| Offset | Name | Access | What it does |
| --- | --- | --- | --- |
| `0x20` | SEGMENT_CONFIG | RW | Chooses lane count and direction for the next segment |
| `0x24` | SEGMENT_LENGTH | RW | Sets how many SCK clocks the next segment lasts |
| `0x28` | SEGMENT_TX | RW | Holds the bits the next transmit segment sends |
| `0x2c` | SEGMENT_RX | RO | Returns the bits the last receive segment captured |
| `0x30` | SEGMENT_COMMAND | WO | Starts a segment; reads return zero |
| `0x34` | SEGMENT_STATUS | RO | Shows whether a transfer runs and whether a segment finished |
| `0x38` | CAPABILITIES | RO | Lists the segment features this controller implements |

**SEGMENT_CONFIG** (`0x20`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | QUAD | 0 uses one data lane; 1 uses DQ[3:0], four bits per clock |
| 2:1 | DIRECTION | 0 transmit, 1 receive, 2 dummy clocks; 3 returns a bus error |

Reset selects single-lane transmit.

**SEGMENT_LENGTH** (`0x24`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 15:0 | CLOCKS | SCK clocks in the segment; reset 8 |

START accepts these lengths and returns a bus error for others:

| Segment | CLOCKS |
| --- | --- |
| Single-lane transmit or receive | 1–32 |
| Quad transmit or receive | 1–8 |
| Dummy, either width | 1–65535 |

**SEGMENT_TX** (`0x28`)

START sends the low `CLOCKS` bits (single) or `4 * CLOCKS` bits (quad) of the 32-bit word, MSB first.

In quad mode each clock sends one nibble, with DQ3 carrying its most significant bit.

**SEGMENT_RX** (`0x2c`)

The 32-bit word holds the right-aligned result of the last completed segment. Transmit and dummy segments publish zero.

Single-lane receive samples DQ1; quad receive samples DQ[3:0], DQ3 most significant.
A read waits while BUSY. A read that enables byte 0 clears SEGMENT_COMPLETE.
The value stays until the next segment completes or reset.

**SEGMENT_COMMAND** (`0x30`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | START | Captures SEGMENT_CONFIG, SEGMENT_LENGTH and SEGMENT_TX, clears SEGMENT_COMPLETE and starts the segment |

A write with START clear does nothing.

**SEGMENT_STATUS** (`0x34`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | BUSY | A DATA frame or a segment is running; same as SPI STATUS.BUSY |
| 1 | COMPLETE | A segment finished; same flag as IRQ_PENDING.SEGMENT_COMPLETE |

**CAPABILITIES** (`0x38`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | QSPI_SEGMENTS | Segment registers exist |
| 1 | WIDTH1 | Single-lane segments work |
| 2 | WIDTH4 | Quad segments work |
| 3 | DUMMY | Dummy-clock segments work |

This controller reads `0xf`.

Wait for idle before staging or START; SEGMENT_CONFIG, SEGMENT_LENGTH or SEGMENT_TX writes and START return a bus error while BUSY.
DATA frames and segments have separate completion flags; consuming one leaves the other alone.
Offset `0x1c` is reserved and returns a bus error. Writes to read-only registers are ignored.

## Use it from C

This example expects a device configured for opcode `0x6b`, a 24-bit address,
eight dummy clocks and quad data. Many parts accept quad reads only after their quad-enable (QE)
status bit is set; check the part's datasheet for that bit and the command that writes it.
The supplied SoC and system already contain this controller and its pins, so the bitstream from
[Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga) needs no rebuild.
Replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_clocks.h"
#include "prism_memory_map.h"
#include "riscv.h"

enum {
    TRANSMIT = 0,
    RECEIVE = 1u << PRISM_SPI_SEGMENT_CONFIG_DIRECTION_SHIFT,
    DUMMY = 2u << PRISM_SPI_SEGMENT_CONFIG_DIRECTION_SHIFT,
    QUAD = PRISM_SPI_SEGMENT_CONFIG_QUAD_MASK
};
volatile uint32_t words[2];
static uint32_t segment(uint32_t config, uint32_t clocks, uint32_t payload)
{
    while (PRISM_SPI->segment_status & PRISM_SPI_SEGMENT_STATUS_BUSY_MASK) {
    }
    PRISM_SPI->segment_config = config;
    PRISM_SPI->segment_length = clocks;
    PRISM_SPI->segment_tx = payload;
    fence();
    PRISM_SPI->segment_command = PRISM_SPI_SEGMENT_COMMAND_START_MASK;
    fence();
    while (!(PRISM_SPI->segment_status & PRISM_SPI_SEGMENT_STATUS_COMPLETE_MASK)) {
    }
    uint32_t result = PRISM_SPI->segment_rx;
    fence();
    return result;
}
int main(void)
{
    PRISM_SPI->irq_enable = 0;
    PRISM_SPI->divider = (PRISM_SPI_CLOCK_HZ + 19999999u) / 20000000u; // SCK at most 10 MHz
    PRISM_SPI->cs_hold = PRISM_SPI_CS_HOLD_ENABLE_MASK;
    fence();
    segment(TRANSMIT, 8, 0x6b); // Quad-output read opcode
    segment(TRANSMIT, 24, 0x123456); // Example byte address
    segment(QUAD | DUMMY, 8, 0);
    words[0] = segment(QUAD | RECEIVE, 8, 0);
    words[1] = segment(QUAD | RECEIVE, 8, 0);
    PRISM_SPI->cs_hold = 0;
    PRISM_GPIO_A->output = words[0] >> 24;
    return 0;
}
```

Wire the flash as [Connect it to board pins](#connect-it-to-board-pins) shows. Then build it,
press CPU_RESETN and upload as in [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink):

```sh
make -C local/blink
make -C local/blink upload PORT=/dev/serial/by-id/YOUR_DEVICE
```

Use an address with known data. Expect the eight LEDs to show the first flash byte in binary,
with LED 0 as bit 0. Each four-byte group is saved in `words` with its first byte in bits 31:24.
Match the opcode, address width and dummy count to the attached part.
A 1-4-4 transaction sends the opcode on one lane and the address, mode bits and data on four;
for one, send the address and mode bits as quad transmit segments before the dummy clocks.
Serialize the entire CS-held transaction across all software users.

## Connect it to board pins

Your system manifest already routes SCK, CS, MOSI and MISO to Pmod JA bits 0–3 and
QSPI DQ0–DQ3 to bits 4–7. Its `[board.spi."mcu.spi"]` entry sets `min_divider = 2` and
`input_delay_ns = 5`. For this flash example, wire the external device to JA as follows.

| JA contact | Flash connection |
| --- | --- |
| 1, 2 | SCK, active-low CS, respectively |
| 7, 8, 9, 10 | IO0, IO1, IO2, IO3, respectively |
| 5 or 11 | Common ground |
| 3, 4 | Leave open for segment transfers |

Use a flash module with 3.3-V-compatible I/O. Supply its power and its DQ2/WP and
DQ3/HOLD pulls as its data sheet specifies. Keep dedicated MOSI (contact 3) separate from IO0 (contact 7).
MOSI stays driven even during receive and dummy segments. DATA frames drive both MOSI
and DQ0 and sample only dedicated MISO (contact 4). Single-lane segments transmit on
DQ0 and receive on DQ1. See the [Pmod contact map](fpga.md#pmod-contacts).

Keep firmware DIVIDER at 2 or more throughout every transfer. The bitstream's timing check
assumes `min_divider = 2`, which allows SCK up to 25 MHz from the 100-MHz peripheral clock.
`input_delay_ns = 5` is the budget for the flash's falling-SCK-to-data delay plus both trace
delays; compare it with your part's data sheet.
If your part and wiring need more, raise `input_delay_ns` or `min_divider` in `configs/system.toml`
(`input_delay_ns` stays below 10 × `min_divider` nanoseconds), rebuild and program as in [Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga),
and keep DIVIDER at or above the raised minimum.
[Peripheral pins](interfaces.md#peripheral-pins) gives the full return-timing and CS setup/hold contract.
Configure CS_HOLD before launch when the flash needs additional CS setup time; release it after its required hold time.
Dummy and receive segments release all four DQ pads. The flash must release them before the next transmit segment.

## Test it

```sh
make sim source/soc/peripherals/spi/component.toml
make sim configs/duo.toml CASE=peripheral_spi
```

Expect the component suite to end with a `PASS sim` line, then `PASS system_tb case=peripheral_spi`
from the SoC case, which checks segment data, lane direction and the SPI interrupt inside the complete SoC.
The component suite also compiles the
[standalone flash example](../source/soc/peripherals/spi/examples/quad_read.c) with the
compiler that `CROSS_COMPILE` selects and prints `PASS example examples/quad_read.c`.
`make sim configs/duo.toml COVERS=spi` runs the SPI component suite and every applicable SoC case tagged `spi`.
