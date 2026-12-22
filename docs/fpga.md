# Build and program an FPGA

Build a bitstream for your [system](glossary.md), program a Nexys Video, RealDigital Urbana or Arrow AXC3000, handle clock and timing failures, connect board pins and port Prism to another board.

## Before you start

- [Install the tools](getting-started.md#2-install-the-tools), including Vivado and its cable drivers, or Placebo or the OpenXC7 tools, and openFPGALoader
- [Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga)
- [Nexys Video reference manual](https://digilent.com/reference/_media/reference/programmable-logic/nexys-video/nexys-video_rm.pdf)
- [Urbana reference manual](https://www.realdigital.org/doc/496fed57c6b275735fe24c85de5718c2) and [Urbana platform notes](../source/platform/urbana/README.md)
- [AXC3000 platform notes](../source/platform/axc3000/README.md) for Agilex 3 boards built with Quartus Prime Pro

## 1. Build a bitstream

Run commands from the repository root with Vivado on your `PATH`, or with `VIVADO`
naming it. The build compiles each SoC's [boot service](glossary.md) with the
RISC-V GCC that [`CROSS_COMPILE`](getting-started.md#3-set-cross_compile) selects.
Check your system manifest before starting the FPGA build:

```sh
make check configs/system.toml
make lint configs/system.toml
make bitstream configs/system.toml EFFORT=high
```

Expect `PASS check:` and lint output with no `%Warning` or `%Error` lines, then
synthesis, placement and routing. The build checks setup and hold timing before
writing the bitstream. Each place-and-route attempt prints
`Strategy <name>: meets timing` or `Strategy <name>: misses timing`. At the end,
expect `bitstream: …/prism_system.bit` and `Bitstream descriptor: …/bitstream.json`.
`EFFORT=high` tries `explore` when the `default` strategy misses timing; the
default `EFFORT=medium` tries `default` only. See
[Synthesis goal and effort](build-system.md#synthesis-goal-and-effort).
The timing and utilization reports sit beside the bitstream.

`bitstream.json` records the manifest, FPGA part, clocks, input hashes and
boot service upload targets; `program` and `upload` check it. A system `synth`,
`route` or `bitstream` deletes it when it starts, so run `bitstream` last before
programming.

To inspect a design without building an image, run one of these commands:

```sh
make synth configs/system.toml
make route configs/system.toml EFFORT=high
```

`synth` produces a netlist and a timing estimate. `route` places and routes the
design and reports timing. `bitstream` reuses an unchanged netlist and each
unchanged place-and-route attempt, so after a `route` that met timing at the same
`EFFORT`, `bitstream` writes the image without routing again.

For SoC-only synthesis, routing or gate-level simulation, pass the SoC manifest and
`PLATFORM=nexys_video`, which supplies the FPGA part:

```sh
make synth configs/duo.toml BOUNDARY=cpu PLATFORM=nexys_video
```

Expect a netlist of both tiles and the fabric, with a timing estimate at the SoC's
`target_clock_mhz`. `BOUNDARY=core` and `BOUNDARY=tile` follow the
[one-tile rule](build-system.md#verbs), so run them on `configs/base.toml`, for
example `make synth configs/base.toml BOUNDARY=tile PLATFORM=nexys_video`.
[Hardware boundaries](build-system.md#hardware-boundaries) lists the `BOUNDARY`
values; [verbs](build-system.md#verbs) and [variables](build-system.md#variables)
list every command and option on this page.

### Use DDR3 on the Nexys Video

Two supplied system manifests bind the [DDR SoC](../configs/ddr.toml) to the
board's 512 MiB DDR3 device. Each controller supplies the SoC's clock.

| System manifest | Controller | CPU clock |
| --- | --- | --- |
| [`configs/system_litedram.toml`](../configs/system_litedram.toml) | [LiteDRAM](../source/platform/nexys_video/litedram/README.md) | 100 MHz |
| [`configs/system_mig.toml`](../configs/system_mig.toml) | [Vivado MiG](../source/platform/nexys_video/README.md#ddr3-through-mig) | 80 MHz |

The commands use LiteDRAM. For MiG, name `configs/system_mig.toml` instead;
Vivado generates the MiG IP during the build. The Prism boot service takes the
application over the J13 UART. Connect the board as in the
[quickstart](nexys_video_quickstart.md).

```sh
make check configs/system_litedram.toml
make bitstream configs/system_litedram.toml EFFORT=max
make program configs/system_litedram.toml
```

Expect a bitstream for the requested clocks and a programmed FPGA. The boot
service starts after the controller trains the DDR3 lanes. To test the address
bits, byte lanes and instruction fetches in upper memory, build and upload the
supplied application with the system manifest you built. Use the serial
device for J13 on your computer.

```sh
make -C examples/ddr_memory
make upload configs/system_litedram.toml APP=examples/ddr_memory/build/program.elf PORT=/dev/serial/by-id/YOUR_DEVICE MONITOR=1
```

Expect `DDR PASS` on the UART. Press CPU_RESETN to return to the boot service.
For a capacity test, build with `make -C examples/ddr_memory SWEEP=1` and
repeat the upload. Expect `DDR SWEEP PASS` followed by `DDR PASS`. The sweep
writes and reads each word between the two 64 KiB areas reserved for the
running application and the boot stacks.
If calibration fails, the controller holds the SoC in reset and the boot
service stays silent. Reprogramming the FPGA starts calibration again.
[Controller and reset contract](interfaces.md#external-ram-controller)

### Build for the RealDigital Urbana

The [Urbana system manifest](../verification/configs/system_urbana.toml) runs
the duo SoC on a RealDigital Urbana at a 50 MHz CPU clock, with GPIO A on LD0–LD7
and SW0–SW7, the UART on the board's USB-UART and PWM on Pmod A. Build it as
the Nexys Video system:

```sh
make check verification/configs/system_urbana.toml
make bitstream verification/configs/system_urbana.toml EFFORT=high
make program verification/configs/system_urbana.toml
```

Expect `PASS check:`, a `bitstream:` line and a programmed FPGA, as in the
steps above. The Urbana has no dedicated reset button, so its platform uses
BTN0, which reads high while pressed: hold BTN0 to reset the SoC, and release it
to start the boot service. Where other steps say to press CPU_RESETN, press and
release BTN0. The [platform notes](../source/platform/urbana/README.md) list its
resources and header pins.

### Build for the Arrow AXC3000 (Quartus Prime Pro)

The [AXC3000 system manifest](../verification/configs/system_axc3000.toml) runs the `base` SoC on an Arrow AXC3000 (`A3CY100BM16AE7S`) at 100 MHz CPU and 50 MHz peripheral clocks, with `TOOLCHAIN=quartus` and `PROGRAMMER=quartus` selected by default. Supported clock rates are 25 MHz directly or `1200 / N` MHz for integer `N` from 3 through 120. Build it with:

```sh
make check verification/configs/system_axc3000.toml
make bitstream verification/configs/system_axc3000.toml EFFORT=high
```

Expect `PASS check:`, `bitstream: …/generated/synth/board/quartus/implementation/prism_system.sof` and `Bitstream descriptor: …/bitstream.json`. Load the `.sof` onto a connected board with `make program verification/configs/system_axc3000.toml`. The board has no `CPU_RESETN` label; `USER_BTN` (active-low) resets the SoC. The [platform notes](../source/platform/axc3000/README.md) list its resources and header pins.

### Build with Placebo

`TOOLCHAIN` chooses the tools that build the bitstream. Install Placebo and its
device data for the board's part ([install the tools](getting-started.md#2-install-the-tools)),
then build with Placebo's place and route on Vivado's netlist:

```sh
export PLACEBO_GRAPH=/path/to/device.pdb PLACEBO_DB_ROOT=/path/to/database
make bitstream configs/system.toml TOOLCHAIN=vivado-placebo
```

Expect `bitstream: …/generated/synth/board/vivado-placebo/implementation/prism_system.bit`
and `Bitstream descriptor: …/bitstream.json`. Vivado synthesizes in this
mode, so its clock-crossing exceptions reach place and route.
`TOOLCHAIN=placebo` builds without Vivado. It reads only the board's constraint
files, so it times clock-domain crossings between different board clocks as
ordinary paths; when such a path misses timing, the failure message lists the
worst paths and suggests `TOOLCHAIN=vivado-placebo`.
[FPGA toolchains](build-system.md#fpga-toolchains) lists what each toolchain
builds and rejects.

### Build with OpenXC7

`TOOLCHAIN=openxc7` builds without Vivado, with Yosys, nextpnr-xilinx and the
Project X-Ray tools. Install them with device data for the board's part
([install the tools](getting-started.md#2-install-the-tools)), then build:

```sh
export OPENXC7_DB_ROOT=/path/to/prjxray-db
make bitstream verification/configs/system_urbana.toml TOOLCHAIN=openxc7
```

Today this build stops in synthesis: the yosys-slang plugin cannot yet read
Prism's SoC RTL ([FPGA toolchains](build-system.md#fpga-toolchains)). Once it
can, expect `bitstream: …/generated/synth/board/openxc7/implementation/prism_system.bit`,
`Timing check: setup-estimate; see …/summary.txt` and
`Bitstream descriptor: …/bitstream.json`. This build checks setup timing within
each clock domain only; a Vivado build of the same system also checks hold
timing and clock-domain crossings. `configs/system.toml`
binds SPI return timing on JA, which this toolchain rejects.
[FPGA toolchains](build-system.md#fpga-toolchains) lists what it checks and
rejects. Program the image with either programmer.

## 2. Handle a clock or timing failure

Read the reported domain and failure: an unsupported clock request and failed
timing need different edits.

`make check` rejects a clock that the board cannot generate before any synthesis
runs, and suggests the nearest accepted rates. The Nexys Video and the Urbana
accept `1000 / N` MHz for integer `N` from 8 through 128 for domains supplied by
the board clock generator. [Change the CPU clock](configuration.md#6-change-the-cpu-clock)
shows the message. The board can use its 100 MHz oscillator directly and
generate up to six other domains. An external RAM controller supplies its
bound CPU domain at the rate in `memory_controller.user_hz`. A component
that declares peripheral clock limits, such as the UART bridge at 100 MHz, rejects
other peripheral rates.

When no strategy meets timing, `bitstream` stops without writing an image:

```text
bitstream: timing does not close at the declared clocks with EFFORT=high; see …/implementation/attempts/explore/run.log
```

The message names the `run.log` of the kept attempt. Every strategy runs in its
own `implementation/attempts/<strategy>/` directory. `implementation/effort.json`
lists every attempt and its [slack](https://docs.amd.com/r/en-US/ug906-vivado-design-analysis/Timing-Metrics)
and names the kept attempt: among completed attempts that miss timing, Prism prefers one
with nonnegative hold slack, then the one with the largest setup slack.
`implementation/` also holds a copy of the kept attempt's `run.log` and reports.
Slack is the margin a path has against its clock; Prism requires zero or positive
setup and hold slack on every constrained path.

### Read the worst path

Near the end of the named `run.log`, Prism prints the worst slacks and the paths
that set them:

```text
System setup/hold timing did not close at its declared clocks (setup <slack> ns; hold <slack> ns).
Worst setup path: <start> -> <end>
Worst hold path: <start> -> <end>
```

A negative `setup` value is a setup failure and a negative `hold` value is a hold
failure. Each path runs from the pad or register that launches the data to the
register input that captures it. `setup_paths.rpt` and `hold_paths.rpt` in the same
directory detail the ten worst setup and hold paths, including the clocks that
launch and capture each one. The `Clock diagnostics (post_route):` lines after the
paths give each clock's own slack, then say where the worst setup path lies from
its launch and capture clocks and whether it starts or ends at a board pad.

For a small setup failure, let place and route try harder before you change
hardware:

```sh
make bitstream configs/system.toml EFFORT=max
```

`max` adds the `extratiming` and `netdelay` strategies after the two `high`
strategies, and one of them may meet timing. The `default` and `explore` attempts
of the `EFFORT=high` run print `Reusing strategy <name>` instead of running again
while their inputs are unchanged. Expect `Strategy <name>: meets timing` and the
`bitstream:` line, or the same stop message with `EFFORT=max`.

When setup still fails, change the manifest value that sets the failing path's
budget, then check the manifest and build again:

```sh
make check configs/system.toml
make bitstream configs/system.toml EFFORT=high
```

Choose the value from where the diagnostics place the worst setup path:

- **SPI or QSPI return path.** The diagnostics print
  `The worst setup path (…) starts or ends at a port`, and the path starts at a
  board pad, such as `ja[7]`. Prism times only the SPI and QSPI return pads among
  board inputs and outputs, and gives every other input and output a false path.
  The budget is the shortest SCK half-period, so a lower CPU clock leaves it
  unchanged; see [Fix an SPI return path](#fix-an-spi-return-path).
- **CPU-domain path.** The diagnostics print
  `The worst setup path (…) stays on the cpu clock.`, and the line of that clock
  includes `retry with cpu = <rate> in [clocks]`. Before you change `cpu`, confirm
  in `setup_paths.rpt` that both ends of the path lie in the CPU, fabric, RAM or
  ROM and that the clock period sets its requirement. An
  [MMIO clock crossing](interfaces.md#mmio-and-clock-crossing) path takes the
  shorter of the CPU and peripheral clock periods as its bound, so lowering
  `cpu` below the peripheral clock's rate leaves that bound unchanged. Then set
  `cpu` to that rate or another accepted lower rate, as in [Change the CPU clock](configuration.md#6-change-the-cpu-clock).
  A synthesis estimate helps choose a rate, but routing determines the final
  paths. When `cpu` and `peripheral` both run at the 100-MHz oscillator
  frequency, as in `configs/system.toml`, they use the oscillator clock directly:
  the path `stays on the cpu and peripheral clock.`, the line starts
  `cpu and peripheral share one clock`, and the suggestion starts
  `if the worst setup path is a cpu-domain path`. A lower `cpu` then moves only
  the CPU, fabric, RAM and ROM to a slower clock, so it helps only when the path
  lies in them rather than in a peripheral such as the SPI controller. When one
  domain clocks both a SoC's CPU and its peripherals, the suggestion says that it
  changes both rates, and `make check` rejects a rate outside an installed
  device's declared clock limits.
- **Peripheral-clock path.** When the diagnostics print
  `The worst setup path (…) stays on the <domain> clock, which no CPU SoC uses`,
  a CPU clock change does not repair it. Read the path and the constraint that
  times it in `setup_paths.rpt`. If the clock period sets its requirement, lower
  that domain's rate in `[clocks]` to an accepted rate that the installed devices
  allow; timer counts, PWM periods and SCK rates follow it.
- **Other paths.** When the diagnostics say that the worst setup path crosses from
  one clock to another, lacks a launch or capture clock, or stays on a clock that
  no domain uses, no clock's own slack covers it. Read its launch and capture
  clocks in `setup_paths.rpt` and the constraint that times it before changing
  hardware.

A line `The <domain> clock also has a same-clock setup path at <slack> ns` names a
second path that fails by the same margin; repair it too.

Expect `Strategy <name>: meets timing` and the `bitstream:` line, or a new worst
path to read. Lowering a clock does not repair a hold failure between registers on
the same clock edge; for a hold failure, read the path in `hold_paths.rpt` and its
clock constraints before changing hardware.
[Program the FPGA](#3-program-the-fpga) to apply the new clocks.

### Fix an SPI return path

`[board.spi."mcu.spi"]` in your system manifest declares the SPI timing that the
build checks: `min_divider` is the smallest DIVIDER firmware writes, and
`input_delay_ns` is the external return delay. The returning bit must arrive
within the shortest SCK half-period, the peripheral clock period times
`min_divider`. To lengthen that half-period from 20 ns to 30 ns on the 100-MHz
peripheral clock, change this line in `configs/system.toml`:

```toml
min_divider = 3 # Firmware keeps DIVIDER at 3 or more: SCK at most 16.7 MHz.
```

The SPI's DIVIDER register resets to 2, and `min_divider` changes only the timing
check. Firmware writes DIVIDER at or above the new minimum before its first
transfer and keeps it there; check every DIVIDER value your applications write.
Alternatively, lower `peripheral` in `[clocks]` to an accepted rate that the
installed devices allow, which lengthens every SCK half-period. Timer counts, PWM
periods and SCK rates follow the peripheral clock.

Keep `input_delay_ns` at your device's clock-to-data delay plus both trace delays,
and keep the return constraints that Prism generates. A smaller budget or a false
path on these pads can let the build pass while the board samples data that
arrives late.

## 3. Program the FPGA

Turn the Nexys Video on and connect J12, labeled PROG, to your computer with a
micro-USB data cable. Program the bitstream built from your system manifest:

```sh
make program configs/system.toml
```

Expect `PROGRAMMED: <device> (<part>) on <target> with <bitstream>`. Every
[hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts)
then starts in the boot service. The FPGA keeps the design until power-off;
the [reference manual](https://digilent.com/reference/_media/reference/programmable-logic/nexys-video/nexys-video_rm.pdf)
describes the board's configuration and its PROG button. `program` finds
`bitstream.json` for the same manifest and rehashes every recorded input before it
opens the hardware server.

| Message | Action |
| --- | --- |
| `No JTAG target matches '*' on localhost:3121; check the PROG/JTAG cable and power` | Connect J12 with a data cable, turn the board on, install the [cable drivers](getting-started.md#2-install-the-tools), then retry |
| `Expected one JTAG target with one FPGA matching '*', found: …; select one with HW_TARGET` | Several cables are connected; choose one with `HW_TARGET`, as below |
| `The bitstream in … is stale; changed or missing since it was built: …` | An input changed after the build; run `make bitstream` with the `EFFORT` that met timing, then program |
| `No bitstream for … in …; run make bitstream … (with the same OUTPUT)` | Build the bitstream for this system manifest, with the same `OUTPUT` if you relocated it |

To choose one of several cables, pass part of its identifier:

```sh
make program configs/system.toml HW_TARGET=CABLE_SERIAL
```

Replace `CABLE_SERIAL` with the identifier from the message. The command matches
that substring within target names; the default `*` matches every cable. Exactly
one matching cable must open and contain one FPGA.
`HW_SERVER` names another Vivado hardware server; the default is `localhost:3121`.
`BITSTREAM=<file>` programs that image without matching it to the manifest.
A build relocated with `OUTPUT` needs the same `OUTPUT` on `program` and `upload`.

To program without Vivado, use [openFPGALoader](https://trabucayre.github.io/openFPGALoader/)
with the board's cable name:

```sh
make program configs/system.toml PROGRAMMER=openfpgaloader CABLE=digilent
```

Expect `Running: openFPGALoader --cable digilent …/prism_system.bit`, then the
harts start in the boot service as with Vivado. `program` checks
`bitstream.json` the same way for either programmer and stops when
openFPGALoader fails. `CABLE` is optional;
[openFPGALoader's cable list](https://trabucayre.github.io/openFPGALoader/compatibility/cable.html)
names the values. `HW_TARGET` and `HW_SERVER` apply only to `PROGRAMMER=vivado`.

Use J13 for applications: [firmware](firmware.md) covers builds and
[UART upload](uart_upload.md) covers upload and recovery. Press CPU_RESETN to
return a system whose UART connects directly to J13 to its boot service after an
application starts.

## 4. Connect signals to board pins

The `[board.pins]` table in your system manifest binds SoC ports to the
[board resources](#board-resources). Each line names a resource, or sets
`resource`, and binds an `input`, `output`, `enable` or `drive_low` endpoint.
`configs/system.toml` uses UART, the LEDs, the switches, JA and JB; JC, the
buttons and the OLED pins are free. [Change board pins](configuration.md#7-change-board-pins)
gives the recipes, and the [system keys](manifests.md#system) list every pin field.

`make check` applies these rules to every binding:

- Separate lines share one connector through `resource` and disjoint `bit`/`width`
  slices. `bit` counts FPGA signals on the connector from zero; the
  [contact table](#pmod-contacts) maps it to contacts. `configs/system.toml` splits
  JA between SPI and QSPI this way.
- Each physical pin has at most one driver, through `output` or `drive_low`.
  A second driver on the same pin fails with `overlapping physical output drivers`.
- Each bit of a SoC input takes exactly one pin. Binding one input bit from two
  pins fails with `multiple physical input drivers`; remove the old binding, such
  as `switches` for `mcu.gpio_in`, before binding the input elsewhere.
- Several SoC inputs can sample the same pin.
- A SoC port that no line names stays unconnected. Once a line binds part of an
  input port, every bit of that port needs a pin, so an eight-bit GPIO bank whose
  input moves to a Pmod uses all eight of its signal pins. That connector then has
  no free slice for another device's pin lines.
- An output-only Pmod binding drives its pins from reset. Include `enable` when
  firmware must release pins for input; firmware then writes OUTPUT before
  OUTPUT_ENABLE for the bits it drives. Unbound bits of a used Pmod stay released.

Use 3.3-V-compatible logic and a common ground. Identify contact 1 on your board
before wiring. Connect an external LED through a current-limiting resistor, with
its cathode toward ground.

A peripheral must expose its signal through the SoC before a pin can use it.
Use [the peripheral tutorial](integration.md#4-expose-the-output) for an unlisted
signal and [interfaces](interfaces.md#peripheral-pins) for input timing.
For [I2C](i2c.md#connect-it-to-board-pins), bind each input with its `drive_low`
output on the same pin and fit external pull-ups to 3.3 V.
For [SPI](peripherals.md#spi) and [QSPI](qspi.md#connect-it-to-board-pins),
`[board.spi."mcu.spi"]` gives the minimum firmware divider and the external
return-delay budget. `configs/system.toml` sets `min_divider = 2`, which allows
up to 25-MHz SCK, and `input_delay_ns = 5`. `input_delay_ns` stays below
the peripheral clock period times `min_divider`. On the supplied 100-MHz
peripheral clock, a divider of 1 allows 50 MHz when timing passes for the
device and trace budget. Keep firmware at or above the declared minimum
throughout transfers. When the build misses timing on these pads,
[fix the SPI return path](#fix-an-spi-return-path).
For [ADC](adc.md#connect-it-to-board-pins), `board.adc` binds an installed ADC to
JXADC contacts 2/8 and supplies its samples from the FPGA's XADC.

## 5. Port to another board

A platform manifest names the FPGA part, the clock generator and the named pin
resources that system manifests bind. This step builds a platform with a clock,
a reset button, a USB-UART and eight LEDs. The values shown are the Nexys Video's;
replace each with your board's, from its reference manual and schematic.

1. Create `source/platform/myboard/platform.toml` with:

   ```toml
   name = "myboard"
   part = "xc7a200tsbg484-1" # FPGA part.
   architecture = "../../memory_primitives/architectures/series7/architecture.toml" # Files that build its memories.

   [system_clock] # Static clock generator; requested clocks are vco_hz / N.
   input_port = "CLK_100MHZ" # Oscillator input port, constrained in clock_reset.xdc.
   reset_port = "CPU_RESETN" # Reset button port, constrained in clock_reset.xdc.
   reset_active = "low" # The button reads low while pressed; use "high" for the opposite.
   input_hz = 100000000 # Oscillator frequency.
   vco_hz = 1000000000 # input_hz / input_divider times a feedback multiplier.
   vco_range_hz = [600000000, 1200000000] # VCO limits of the FPGA's clock primitive.
   input_divider = 1
   feedback_multiplier_range = [2, 64]
   feedback_multiplier_step = 0.125
   max_generated_domains = 6 # Domains other than the oscillator frequency.
   min_divider = 8 # Highest generated clock: vco_hz / 8 = 125 MHz.
   max_divider = 128
   primitive = "MMCME2_BASE"
   buffer = "BUFG"
   output_count = 7
   inverted_output_count = 4
   uncertainty_ns = "0.200"
   constraints = ["pins/clock_reset.xdc"]

   [pin_buffers]
   bidirectional = "IOBUF"
   output = "OBUF"

   [configuration_properties] # Configuration bank settings from the board's reference manual.
   CFGBVS = "VCCO"
   CONFIG_VOLTAGE = "3.3"

   [resources.uart_rx]
   port = "uart_rx"
   width = 1
   directions = ["input"]
   constraints = ["pins/uart_rx.xdc"]

   [resources.uart_tx]
   port = "uart_tx"
   width = 1
   directions = ["output"]
   constraints = ["pins/uart_tx.xdc"]

   [resources.leds]
   port = "led"
   width = 8
   directions = ["output"]
   constraints = ["pins/led.xdc"]
   ```

   The directory name uses lowercase letters, digits, `_` and `-`. A request equal
   to `input_hz` uses the oscillator directly; every other request is `vco_hz`
   divided by an integer from `min_divider` to `max_divider`. Review every value
   for your board, including another Artix-7 board with a 100-MHz oscillator:
   `part` names the exact device, package and speed grade; the VCO and divider
   limits come from that device's data sheet for its speed grade; and the
   `[configuration_properties]` values match the board's configuration bank.
   `architecture` names the files that build memories on the part's FPGA family; for a family without one,
   [add its memories](memory.md#add-an-fpga-architectures-memories).
   [Platform keys](manifests.md#platforms) describe every key, and
   [Connect clocks and reset](architecture.md#4-connect-clocks-and-reset) gives the
   reset obligations.

2. Create one constraint fragment per resource in `source/platform/myboard/pins/`.
   Each line sets a port's package pin and I/O standard from your board's reference.
   `make check` validates the platform's resources, clocks, widths and constraint
   file paths without running Vivado. Synthesis stops with
   `Unconstrained physical port: <port>` for a port without a package pin or I/O
   standard, and `make bitstream` checks timing; no step compares the pins and
   standards with your board, so copy each from its schematic.
   Create `source/platform/myboard/pins/clock_reset.xdc` with:

   ```tcl
   set_property -dict {PACKAGE_PIN R4 IOSTANDARD LVCMOS33} [get_ports CLK_100MHZ]
   create_clock -name board_clk -period 10.000 [get_ports CLK_100MHZ]
   set_property -dict {PACKAGE_PIN G4 IOSTANDARD LVCMOS15} [get_ports CPU_RESETN]
   ```

   Create `source/platform/myboard/pins/uart_rx.xdc` with:

   ```tcl
   set_property -dict {PACKAGE_PIN V18 IOSTANDARD LVCMOS33} [get_ports uart_rx]
   ```

   Create `source/platform/myboard/pins/uart_tx.xdc` with:

   ```tcl
   set_property -dict {PACKAGE_PIN AA19 IOSTANDARD LVCMOS33} [get_ports uart_tx]
   ```

   Create `source/platform/myboard/pins/led.xdc` with:

   ```tcl
   set_property -dict {PACKAGE_PIN T14 IOSTANDARD LVCMOS25} [get_ports {led[0]}]
   set_property -dict {PACKAGE_PIN T15 IOSTANDARD LVCMOS25} [get_ports {led[1]}]
   set_property -dict {PACKAGE_PIN T16 IOSTANDARD LVCMOS25} [get_ports {led[2]}]
   set_property -dict {PACKAGE_PIN U16 IOSTANDARD LVCMOS25} [get_ports {led[3]}]
   set_property -dict {PACKAGE_PIN V15 IOSTANDARD LVCMOS25} [get_ports {led[4]}]
   set_property -dict {PACKAGE_PIN W16 IOSTANDARD LVCMOS25} [get_ports {led[5]}]
   set_property -dict {PACKAGE_PIN W15 IOSTANDARD LVCMOS25} [get_ports {led[6]}]
   set_property -dict {PACKAGE_PIN Y13 IOSTANDARD LVCMOS25} [get_ports {led[7]}]
   ```

   Port names in the fragments match each resource's `port`, with `[n]` for bit n.
   Keep peripheral RTL independent of package pins.

3. In your system manifest, set `platform = "myboard"` under `[board]`, and keep
   only the `[board.pins]` lines for the resources your platform declares:

   ```toml
   [board.pins] # Resource name on the left; SoC signal on the right.
   uart_rx = { input = "mcu.uart_rx" }
   uart_tx = { output = "mcu.uart_tx" }
   leds = { output = "mcu.gpio_out" }
   ```

   Delete the `[board.spi."mcu.spi"]` table, because no SPI input reaches a pin.

4. Build and program:

   ```sh
   make check configs/system.toml
   make lint configs/system.toml
   make bitstream configs/system.toml EFFORT=high
   make program configs/system.toml
   ```

   Expect `PASS check:`, passing routed timing and a `PROGRAMMED:` line. Test UART
   and an LED on the board before adding resources for more devices.

For a board that matches an existing platform except for some resources, give
`source/platform/<board>/platform.toml` an `extends` line and only the tables that differ:

```toml
extends = "../nexys_video/platform.toml" # Part, clock and every other resource.

[resources.jd] # Pmod JD, constrained by this directory's pins/jd.xdc.
port = "jd"
width = 8
directions = ["input", "output", "enable"]
constraints = ["pins/jd.xdc"]
```

Inherited constraint files stay in the parent's directory.

## Board resources

These are the Nexys Video's resources; the Urbana's are in its
[platform notes](../source/platform/urbana/README.md#pin-constraints).
The last column shows what `configs/system.toml` connects.

| Resource | Width | Direction | In `configs/system.toml` |
| --- | --- | --- | --- |
| `ja` | 8 | Input, output, per-bit enable | SPI SCK, CS, MOSI, MISO (bits 0–3); QSPI DQ0–3 (bits 4–7) |
| `jb` | 8 | Input, output, per-bit enable | PWM channels 0–7 |
| `jc` | 8 | Input, output, per-bit enable | Free |
| `leds` | 8 | Output | GPIO A outputs |
| `switches` | 8 | Input | GPIO A inputs |
| `buttons` | 5 | Input; left, right, up, down, center in bits 0–4 | Free |
| `uart_rx`, `uart_tx` | 1 each | Input, output respectively | J13 UART |
| `oled_dc`, `oled_res`, `oled_sclk` | 1 each | Output | Free |
| `oled_sdin`, `oled_vbat`, `oled_vdd` | 1 each | Output | Free |
| `jxadc` | 2 | VAUX0 positive/negative through `board.adc` | Free |

`board.adc = { resource = "jxadc", peripheral = "mcu.adc" }` reserves the converter
for one installed ADC. Analog resources use this binding rather than `[board.pins]`.

## Pmod contacts

The same numbering applies to JA, JB and JC. Use the board's connector labels and
orientation from the
[reference manual](https://digilent.com/reference/_media/reference/programmable-logic/nexys-video/nexys-video_rm.pdf).

| Signal bit | Contact |
| --- | --- |
| 0 | 1 |
| 1 | 2 |
| 2 | 3 |
| 3 | 4 |
| 4 | 7 |
| 5 | 8 |
| 6 | 9 |
| 7 | 10 |

Contacts 5 and 11 are ground; contacts 6 and 12 supply 3.3 V.
