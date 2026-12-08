# Read ADC samples

Add an ADC to your [SoC](glossary.md), read an analog voltage on the Nexys Video's JXADC connector from C and check the result on the LEDs.

## Before you start

- [Check your SoC and system manifests](nexys_video_quickstart.md#1-check-your-soc-and-system-manifests)
- [Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga)
- [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink)
- [Register conventions, names and interrupts](peripherals.md#register-conventions-names-and-interrupts)
- [Add a device](configuration.md#add-a-device)

## What it does

An analog-to-digital converter turns a voltage into a number. On the Nexys Video,
the converter is the FPGA's XADC. Prism's board adapter runs it continuously over
a fixed set of channels: the die temperature, three supply voltages, the dedicated
VP/VN input and VAUX0 on JXADC. Each result arrives as a sample: a 16-bit
result word tagged with the number of the channel it came from.

The ADC peripheral keeps one sample at a time. With CONTROL.ENABLE set, it accepts
the next sample from the channel that CHANNEL selects and holds it until software
reads SAMPLE. It drops samples from other channels, and a matching sample that
arrives while it still holds one sets OVERRUN.

## Add it to your SoC manifest

Append this block to `configs/duo.toml`:

```toml
[peripherals.adc] # Sample register fed by the board's XADC.
component = "../source/soc/peripherals/adc/component.toml"
connections = { adc_sample = "adc_sample", adc_sample_channel = "adc_sample_channel", adc_sample_valid = "adc_sample_valid", adc_enable = "adc_enable", adc_channel_select = "adc_channel_select" }
```

The supplied map already reserves the `adc` region and interrupt source, and its
`[exempt]` table has the entry a [watchdog](watchdog.md) needs when your SoC
installs one. [Add a device](configuration.md#add-a-device) explains the steps every device shares.

To move samples with a [DMA](dma.md) channel, also add
`dma_requests = { sample = "adc_sample" }` to the block and install DMA
([request sources](dma.md#request-sources)). The request is high while SAMPLE
holds an unread sample, so a REPEAT channel reading SAMPLE fills a ring buffer.

```sh
make check configs/duo.toml
```

Expect `PASS check: …/configs/duo.toml`.

## Registers

Every write and every consuming read needs byte 0 enabled.

| Offset | Name | Access | What it does |
| --- | --- | --- | --- |
| `0x00` | CONTROL | RW | Enables capture of matching samples and drives adc_enable |
| `0x04` | CHANNEL | RW | Chooses which converter channel's samples the slot accepts |
| `0x08` | STATUS | RO | Shows whether a sample waits, whether one was lost, and whether capture is on |
| `0x0c` | SAMPLE | RO | Returns the held sample with its channel tag; reading it frees the slot |
| `0x10` | IRQ_ENABLE | RW | Chooses which IRQ_PENDING events raise the interrupt |
| `0x14` | IRQ_PENDING | RO/W1C | Shows sample and overrun events; W1C discards them |

**CONTROL** (`0x00`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | ENABLE | 1 captures matching samples and drives the producer's enable; reset 0 |

**CHANNEL** (`0x04`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 4:0 | SELECT | Channel ID whose samples the slot accepts; reset 3 |

SELECT accepts the XADC channel numbers below:

| SELECT | XADC input |
| --- | --- |
| 0 | Die temperature |
| 1 | VCCINT core supply |
| 2 | VCCAUX auxiliary supply |
| 3 | VP/VN dedicated analog input |
| 6 | VCCBRAM block-RAM supply |
| 16 | VAUX0 auxiliary analog input 0 |

Other SELECT values return a bus error and leave CHANNEL as it is.

**STATUS** (`0x08`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | SAMPLE_VALID | The slot holds an unread sample |
| 1 | OVERRUN | A matching sample arrived while the slot was full and was dropped |
| 2 | ENABLED | Copy of CONTROL.ENABLE |

**SAMPLE** (`0x0c`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 15:0 | DATA | Converter result |
| 20:16 | CHANNEL | Channel ID the sample came from |
| 31 | VALID | 1 when the word holds a sample |

A read that enables byte 0 consumes the sample and clears SAMPLE_VALID; a read without byte 0 returns the word and leaves the sample in place.
Read the full SAMPLE word once to consume a coherent data/tag pair. An empty slot reads as zero.

**IRQ_ENABLE**, **IRQ_PENDING** (`0x10`, `0x14`)

| Bits | Field | Meaning |
| --- | --- | --- |
| 0 | SAMPLE_VALID | Same flag as STATUS.SAMPLE_VALID; W1C discards the held sample |
| 1 | OVERRUN | Same flag as STATUS.OVERRUN; W1C clears it |

IRQ_PENDING shows both flags whether or not IRQ_ENABLE is set; IRQ_ENABLE only masks the interrupt output.

A matching arrival fills an empty slot; an arrival while occupied is dropped and sets OVERRUN.
A consuming read frees the slot for a same-edge arrival. A fresh overrun wins its W1C.
Changing ENABLE or SELECT clears the slot and OVERRUN, keeps IRQ_ENABLE, and ignores a sample arriving on that edge.
Writing the current value leaves the slot alone. Writes to STATUS or SAMPLE return a bus error.

## Use it from C

Refresh the SDK so the application sees `PRISM_ADC` in `prism_memory_map.h`:

```sh
make sdk configs/duo.toml OUTPUT_DIR=local/blink
```

Expect `SDK: …/local/blink (base, rv32imac_zicsr_zifencei)`. The refresh keeps your `main.c`.

CHANNEL resets to 3, the dedicated VP/VN input, which the Nexys Video binding ties
to zero. The example therefore writes 16 to CHANNEL to read VAUX0 on JXADC.
Replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_memory_map.h"

int main(void)
{
    PRISM_GPIO_A->output = 0;
    PRISM_ADC->irq_enable = 0;
    PRISM_ADC->channel = 16u; // XADC VAUX0
    PRISM_ADC->control = PRISM_ADC_CONTROL_ENABLE_MASK;
    for (uint32_t poll = 0; poll < 1000000u; ++poll) {
        uint32_t sample = PRISM_ADC->sample;
        if (sample & PRISM_ADC_SAMPLE_VALID_MASK) {
            PRISM_GPIO_A->output = 0x80u | ((sample >> 9) & 0x7fu);
            return 0;
        }
    }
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

Expect LED 7 to light for a valid VAUX0 sample. LEDs 6–0 show the upper seven conversion bits.
All LEDs stay off if polling expires. The full 12-bit result is in SAMPLE bits 15:4.
To take samples from an interrupt instead of polling, define `adc_irq_handler`
and set the enables that [Interrupts](peripherals.md#interrupts) lists; a byte-0
read of SAMPLE in the handler consumes the sample and clears IRQ_PENDING.SAMPLE_VALID.

## Connect it to board pins

Append this table to `configs/system.toml`:

```toml
[board.adc]
resource = "jxadc"
peripheral = "mcu.adc"
```

`mcu.adc` names the device `adc` in the SoC instance `mcu`.
Rebuild and program as in [Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga):

```sh
make check configs/system.toml
make bitstream configs/system.toml EFFORT=high
make program configs/system.toml
```

Expect `PASS check: …/configs/system.toml`, a bitstream that meets timing, and the `PROGRAMMED:` line.
`board.adc` connects the device to the board's XADC through Prism's adapter, which
runs the converter at 25 MHz, the 100-MHz peripheral clock divided by 4.
Channel 16 reads VAUX0 on JXADC contacts 2 (positive) and 8 (negative).
For a first reading with no signal generator, connect both contacts 2 and 8 to JXADC ground.
Expect LED 7 on and a conversion near zero. For a single-ended source, keep contact 8
grounded, connect the source return to board ground and apply the signal to contact 2.
One ADC peripheral owns this converter.
This binding ties the dedicated VP/VN pair to zero, so channel 3 measures no external signal.

Prism sets the JXADC pins to LVCMOS12, which matches the board's VADJ supply at its
default 1.2 V, so keep VADJ at 1.2 V. The
[Digilent reference manual, Power Supplies](https://digilent.com/reference/_media/reference/programmable-logic/nexys-video/nexys-video_rm.pdf#page=6)
lists the banks VADJ supplies.

The adapter uses unipolar inputs. Keep the positive input 0–1 V above the negative
input, the negative input within 0–0.5 V of analog ground, and each input at or
below VADJ, as [UG480, Analog Inputs](https://docs.amd.com/r/en-US/ug480_7Series_XADC/Analog-Inputs)
specifies for unipolar mode. With the negative input grounded, drive the positive input within 0–1 V.
Attenuate and filter external signals for these limits; the connector's series
resistors and optional filter capacitors do not scale the input voltage.
Use the [board schematic](https://digilent.com/reference/_media/reference/programmable-logic/nexys-video/nexys_video_sch.pdf#page=1)
and [XADC requirements](../source/platform/nexys_video/README.md#analog-input) for the input network.

Keep JTAG tools, such as Vivado's XADC monitor, off the XADC while the application
samples. The adapter waits for each conversion result, and a JTAG access that takes
over the converter's register port can hold that wait until reset
([UG480, DRP JTAG interface](https://docs.amd.com/r/en-US/ug480_7Series_XADC/DRP-JTAG-Interface)).

## Test it

```sh
make sim source/soc/peripherals/adc/component.toml
make sim source/platform/nexys_video/adc/component.toml
make sim configs/duo.toml CASE=peripheral_adc
```

Expect each component suite to end with a `PASS sim` line, then `PASS system_tb case=peripheral_adc`
from the SoC case, which checks sample delivery and the ADC interrupt inside the complete SoC.
The benches drive digital samples, and the adapter bench replaces the XADC with a
digital model of its pins, so an analog measurement needs the board and suitable input wiring.
`make sim configs/duo.toml COVERS=adc` runs the ADC component suite and every applicable SoC case tagged `adc`.
