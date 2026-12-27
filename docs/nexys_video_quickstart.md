# Quickstart: run firmware on a Nexys Video

Build Prism's dual-core duo microcontroller for a Nexys Video, run a blink program on it, then add hardware to it.

## Before you start

- [Install the tools](getting-started.md#2-install-the-tools), including Vivado, its cable drivers, PlatformIO and PySerial
- [Set CROSS_COMPILE](getting-started.md#3-set-cross_compile)
- A Nexys Video with its 12 V power supply and two micro-USB data cables

## 1. Check your SoC and system manifests

A [manifest](glossary.md) is a TOML file that describes hardware.
Your [SoC](glossary.md) manifest, `configs/duo.toml`, lists the processor, memories
and peripherals. Your [system](glossary.md) manifest, `configs/system.toml`,
connects that SoC to clocks and board pins. Run every command from the repository
root. The steps below edit both files in place; copy a file first if you want to
keep the original.

duo has two RV32IMAC Base cores with instruction and data caches, each running one
[hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts).
It has 64 KiB of RAM, a 4 KiB ROM holding the [boot service](glossary.md), and a
UART, GPIO bank, PWM, SPI with quad-SPI lanes, timer and interrupt controller.
Comments in `configs/duo.toml` say what each line or block selects.

Your system manifest runs duo as the instance `mcu`, with a 100-MHz CPU clock and
a 100-MHz peripheral clock, and connects it to the board:

| Board part | Connected to |
| --- | --- |
| J13 micro-USB | UART, 115200 baud |
| LEDs 0–7 | GPIO A outputs 0–7 |
| Switches 0–7 | GPIO A inputs 0–7 |
| Pmod JA contacts 1–4 | SPI SCK, CS, MOSI and MISO |
| Pmod JA contacts 7–10 | Quad-SPI DQ0–DQ3 |
| Pmod JB contacts 1–4 and 7–10 | PWM channels 0–7 |

Check both manifests:

```sh
make check configs/duo.toml
make check configs/system.toml
```

`make check` validates a manifest: components, addresses, interrupts, clocks and pin
connections. It also generates the files that later commands use. For a system it
compiles the boot service with the compiler that `CROSS_COMPILE` selects. Expect
`PASS check: …/configs/duo.toml`, then a `loader: … bytes` line and
`PASS check: …/configs/system.toml`.

## 2. Build and program the FPGA

Connect the 12 V supply and turn the board on with its power switch. Connect J12,
labeled PROG, and J13, labeled UART, to your computer with micro-USB data cables:
J12 programs the FPGA, and J13 carries your programs and their serial output.

```sh
make bitstream configs/system.toml
```

`make bitstream` runs Vivado synthesis, placement and routing for the whole system,
checks timing at the clocks in `[clocks]`, and writes the FPGA image and
`bitstream.json`, which lists every file the image was built from. Each placement attempt
prints whether it meets timing. Expect `Strategy default: meets timing`, or
`Strategy default: misses timing` followed by `Strategy explore: meets timing`,
then `bitstream: …/prism_system.bit` and `Bitstream descriptor: …/bitstream.json`.
When both strategies miss, the build stops with
`bitstream: timing does not close at the declared clocks with EFFORT=high` and
writes no image. Then run the same command with `EFFORT=max`, which tries two more
strategies and may meet timing. If it also stops,
[read the worst path](fpga.md#read-the-worst-path): it shows whether to lower the
CPU clock or slow the SPI return timing.

```sh
make program configs/system.toml
```

`make program` loads that bitstream into the FPGA through J12. Expect a line that
starts with `PROGRAMMED:` and names the `xc7a200t` part. If it reports
`No JTAG target matches`, follow [Program the FPGA](fpga.md#3-program-the-fpga).

The FPGA keeps the design until the board loses power. Both harts start in the
boot service, which waits for a program on J13. To restart the CPU, press the
CPU_RESETN button. The PROG button and the power switch remove the design that
`make program` loaded, so after using either one, run
`make program configs/system.toml` again. The
[Nexys Video reference manual](https://digilent.com/reference/_media/reference/programmable-logic/nexys-video/nexys-video_rm.pdf)
shows where each button is.

## 3. Build and upload blink

```sh
make sdk configs/system.toml OUTPUT_DIR=local/blink
```

`make sdk` creates a firmware application for your SoC in `local/blink`: a header
with the registers of every installed device, a header with your system's clock
rates, the linker script and runtime for duo's memory map, PlatformIO and Make build files, editor settings and a starter
`main.c`. It then runs PlatformIO once to prepare the application. Expect
`SDK: …/local/blink (base, rv32imac_zicsr_zifencei)`. If that preparation fails,
the command prints `PlatformIO setup failed; inspect …/local/blink/sdk/setup.log`;
that file holds PlatformIO's output.

When `make sdk` creates `local/blink/main.c`, the file contains the complete blink
application below. If `main.c` already exists, `make sdk` keeps it. To run this
program, replace its contents with:

```c
#include <stdint.h>
#include "prism_memory_map.h"
#include "riscv.h"
#include "trap.h"

int main(void)
{
    PRISM_GPIO_A->output = 0;
    PRISM_GPIO_A->output_enable = 1u;
    for (;;) {
        PRISM_GPIO_A->toggle = 1u;
        // Adjust the delay for the CPU clock and desired blink interval.
        for (volatile uint32_t delay = 0; delay < 1000000u; ++delay) {
        }
    }
}
```

`PRISM_GPIO_A` points at GPIO A's registers; `prism_memory_map.h` defines it from
your SoC manifest's `[peripherals.gpio_a]` block. Writing 1 to bit 0 of `toggle`
inverts output 0, which drives LED 0. Hart 0 runs `main`; hart 1 waits in the boot
service until software wakes it, as
[run code on both harts](firmware.md#4-run-code-on-both-harts) shows.

```sh
make -C local/blink
```

`make -C local/blink` runs the application's Makefile, which builds the program
with PlatformIO. Expect the build to produce `local/blink/.pio/build/prism/firmware.elf`.

Find J13's serial device:

```sh
ls /dev/serial/by-id/
```

Unplug J13, list again, and use the entry that disappeared; then plug J13 back in.
[Find the port](uart_upload.md#1-upload-an-application) covers serial access.
Press and release CPU_RESETN so hart 0 waits in the boot service, then upload,
replacing `YOUR_DEVICE`:

```sh
make -C local/blink upload PORT=/dev/serial/by-id/YOUR_DEVICE
```

`upload` rebuilds the program if needed and sends it through J13 to the boot
service, which copies it into RAM, checks its CRC and starts it. Expect these two
lines in the output, with the image size in place of `N`:

```text
Press the board's reset button before upload to enter the boot service. FPGA configuration is unchanged.
Uploaded and CRC-verified N bytes; application is starting.
```

Expect LED 0 to blink. To run an edited program, press CPU_RESETN and repeat the
upload command. If the upload fails, look up its message in
[upload recovery](uart_upload.md#2-recover-an-upload).

## 4. Edit your hardware

Your SoC manifest decides which hardware exists:

| Key or table | What it decides |
| --- | --- |
| `[[tiles]]` | The core, its ISA, its caches and their settings, and how many copies |
| `fabric` | How the tiles share memory |
| `memory` | Addresses, RAM and ROM sizes and interrupt sources |
| `[components]` | RAM, ROM and bus implementations |
| `[peripherals.<name>]` | One installed device, named `<name>`: its implementation and SoC ports |

Each peripheral's `connections` names the SoC ports it creates; `[board.pins]` in
your system manifest connects those ports to board pins. An edit to either
manifest needs a new bitstream. An edit to the SoC manifest also needs a refreshed
SDK, because the register header and hart count come from it.

As an example, add a second GPIO bank, GPIO B, and read the five push buttons with
it. Append to `configs/duo.toml`:

```toml
[peripherals.gpio_b] # GPIO B: five buttons and switches 5-7.
component = "../source/soc/peripherals/gpio/component.toml"
connections = { gpio_in = "gpio_b_in", gpio_out = "gpio_b_out", gpio_oe = "gpio_b_oe" }
```

The name `gpio_b` selects the memory map's `gpio_b` address region and interrupt
source, which the supplied map already reserves, and names the bank
`PRISM_GPIO_B` in C. Add these lines under `[board.pins]` in `configs/system.toml`:

```toml
buttons = { input = "mcu.gpio_b_in", width = 5 } # GPIO B inputs 0-4 read the buttons.
switches_b = { resource = "switches", bit = 5, source_bit = 5, width = 3, input = "mcu.gpio_b_in" } # Inputs 5-7 read switches 5-7.
```

`mcu` is the instance name from `[socs.mcu]`. Every bit of a connected input needs
a pin, so switches 5–7 fill inputs 5–7. One pin can feed several inputs; the second
line needs a new name and `resource = "switches"` because `switches` already names
GPIO A's connection. GPIO B's outputs stay unconnected.

Rebuild the hardware and program it:

```sh
make check configs/duo.toml
make check configs/system.toml
make bitstream configs/system.toml
make program configs/system.toml
```

Expect the results of steps 1 and 2. `make program` refuses a bitstream built
before a manifest edit, so run `make bitstream` first.

Refresh the SDK so its header defines `PRISM_GPIO_B`:

```sh
make sdk configs/system.toml OUTPUT_DIR=local/blink
```

A refresh replaces the generated files and keeps your `main.c`. Replace
`local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_memory_map.h"

int main(void)
{
    PRISM_GPIO_A->output = 0;
    PRISM_GPIO_A->output_enable = 0xffu;
    for (;;) {
        // Buttons 0-4 are left, right, up, down and center; a pressed button reads 1.
        PRISM_GPIO_A->output = PRISM_GPIO_B->input & 0x1fu;
    }
}
```

Press CPU_RESETN, then run the upload command from step 3. Expect each button to
light one LED while you hold it: left LED 0, right LED 1, up LED 2, down LED 3 and
center LED 4.

To return to the supplied manifests, run
`git restore configs/duo.toml configs/system.toml`.
[Configuration](configuration.md) has recipes for the other edits: ISA extensions,
the core and caches, the tile count, memory sizes, devices, clocks, pins and a
second SoC. Its [rebuild table](configuration.md#after-a-hardware-change) lists what
to redo after each one.
