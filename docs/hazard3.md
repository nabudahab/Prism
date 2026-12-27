# Use Hazard3

You will install the pinned Hazard3 source, run it as the one tile of `configs/base.toml`, simulate an application on it and build it for a board.

## Before you start

- [Tools](getting-started.md#2-install-the-tools), including PlatformIO for steps 3 and 4
- [Board and tools](nexys_video_quickstart.md#before-you-start), for step 4
- [The one-tile SoC manifest, `configs/base.toml`](../configs/base.toml)
- [Direct and cached cores](interfaces.md#direct-and-cached-cores)
- [Hazard3 documentation at the pinned revision](https://github.com/Wren6991/Hazard3/tree/8af992930f71a69b0e06c38734c1094f41a05ca0/doc)

## 1. Install the pinned source

Prism builds unmodified [Hazard3 v1.1.1](https://github.com/Wren6991/Hazard3/commit/8af992930f71a69b0e06c38734c1094f41a05ca0)
from a [Git submodule](https://git-scm.com/docs/git-submodule). Upstream's
[release notes](https://github.com/Wren6991/Hazard3/blob/8af992930f71a69b0e06c38734c1094f41a05ca0/doc/sections/release_notes.adoc)
list what each version changes. Hazard3 is distributed under the
[Apache-2.0 licence](https://github.com/Wren6991/Hazard3/blob/8af992930f71a69b0e06c38734c1094f41a05ca0/LICENSE).
Run:

```sh
git submodule update --init --depth 1 source/core_tiles/hazard3/upstream
```

Expect step 2's `make check` to pass. While the source is missing, Prism stops
with `initialize the submodule with` and a `git submodule update --init` command
for that path.
Builds read the commit that the parent repository's index records, so edits
under `upstream/` have no effect. If a build reports an unexpected vendor build
input, run `make clean` and build again.

## 2. Test the connection

`configs/base.toml` has one tile on the direct fabric. Replace its `[[tiles]]` block with:

```toml
[[tiles]]
core = "../source/core_tiles/hazard3/core.toml"
instruction_cache = "../source/caches/uncached/component.toml"
data_cache = "../source/caches/uncached/component.toml"
```

This tile uses uncached transports for both channels. Run:

```sh
make check configs/base.toml
make lint configs/base.toml
make sim source/core_tiles/hazard3/core.toml
```

Expect `PASS check:` with the path of `configs/base.toml`, then lint output with
no `%Warning` or `%Error` lines. The component suite prints
`PASS ahb_to_blocking_tb`, `PASS cache_adapter_tb`,
`PASS core_tile_tb case=directed` and
`PASS core_tile_tb case=masked_wfi_ordinary`, then
`Summary: 0 skipped, 0 coverage warnings` and a final `PASS sim` line with the path
of `source/core_tiles/hazard3/core.toml`.

To run every bench and program case of the SoC, including these, run:

```sh
make sim configs/base.toml
```

Expect a `Summary:` line and a final `PASS sim` line with the path of `configs/base.toml`.
The coverage inventory prints one `WARN no dedicated benches for pinned third-party modules`
line for the upstream modules.
The Prism Hazard3 tile publishes no [retirement records](glossary.md), so its
program cases check signatures and final RAM without a Spike comparison.

To [profile stalls](verification.md#profile-stalls-and-compare-runs) on hart 0, run

```sh
make benchmark configs/base.toml PROGRAM=benchmarks/binary_search.c PROFILE=1 PROFILE_TRACE=1000
```

Expect `Performance profile:` with the path to `profile.json`. The
[simulation probe](../source/core_tiles/hazard3/rtl/core_performance_probe.svh)
reads the event that increments `minstret` and the CPU's internal stall
signals. The probe depends on the signal names at the pinned revision.
The benchmark still checks its result and measures cycles with `mcycle`.

Hazard3 tiles also share coherent memory with other harts in a
[tile array](glossary.md), beside Hazard3 or other cores. To run two Hazard3
harts on `atomic_snoop`, replace the `[[tiles]]` block of `configs/duo.toml` with:

```toml
[[tiles]]
count = 2
core = "../source/core_tiles/hazard3/core.toml"
instruction_cache = "../source/caches/uncached/component.toml"
data_cache = "../source/caches/uncached/component.toml"
```

Run:

```sh
make sim configs/duo.toml CASE=coherent_atomics
```

Expect `PASS system_tb case=coherent_atomics`.
[Change the tile count or fabric](configuration.md#3-change-the-tile-count-or-fabric)
mixes Hazard3 with Base and Singlecycle tiles.

## 3. Build an application

Steps 2 and 3 use `configs/base.toml`. Keep Hazard3 selected there, then create an
application for this SoC in `local/hazard3-app`:

```sh
make sdk configs/base.toml OUTPUT_DIR=local/hazard3-app
```

Expect `SDK:`, the application path and
`(hazard3, rv32imacb_zicsr_zifencei_zbkb_zcb_zcmp)`. The ABI is `ilp32`.
The `isa` line in `source/core_tiles/hazard3/core.toml` sets the CPU
extensions and compiler profile, including Zcb and Zcmp. An `isa` line in the
SoC manifest's `[[tiles]]` block replaces it for that tile.

To simulate an application on the complete CPU, replace
`local/hazard3-app/main.c` with the greeting program from
[Simulate an application](firmware.md#2-simulate-an-application). Use these
commands instead of that section's, which build `local/blink` for `configs/duo.toml`:

```sh
make -C local/hazard3-app
make sim configs/base.toml APP=local/hazard3-app/.pio/build/prism/firmware.elf EXPECT='Hello from Prism!'
```

Expect the build to write `.pio/build/prism/firmware.elf` in `local/hazard3-app`,
then the simulation to print `Hello from Prism!` and
`PASS: application UART EXPECT matched`. Use the same manifest for the SDK and the
simulation, because the number of harts sets the application's stack bounds.

Return `configs/base.toml` to the Base tile:

```sh
git restore configs/base.toml
```

## 4. Build for the board

`configs/system.toml` builds the SoC in `configs/duo.toml` and connects that SoC's
PWM outputs to board pins. `configs/base.toml` has no PWM, so the board build
needs Hazard3 selected in `configs/duo.toml`. Set the direct fabric there:

```toml
fabric = "../source/memory_fabrics/direct/fabric.toml"
```

and replace the `[[tiles]]` block with:

```toml
[[tiles]]
core = "../source/core_tiles/hazard3/core.toml"
instruction_cache = "../source/caches/uncached/component.toml"
data_cache = "../source/caches/uncached/component.toml"
```

Start with a CPU clock slower than the supplied 100 MHz, to leave timing margin for
Hazard3. In `configs/system.toml`, set it under `[clocks]`:

```toml
cpu = 20
```

[Change the CPU clock](configuration.md#6-change-the-cpu-clock) lists the other
rates that the board accepts. Check the SoC and the system:

```sh
make check configs/duo.toml
make lint configs/duo.toml
make check configs/system.toml
```

Expect `PASS check:` with each manifest's path, and lint output with no `%Warning`
or `%Error` lines. Rebuild the SDK and firmware for `configs/duo.toml`, because the
step 3 application was built for `configs/base.toml`:

```sh
make sdk configs/system.toml OUTPUT_DIR=local/hazard3-app
make -C local/hazard3-app
```

Expect the same `SDK:` line as in step 3, then a new `firmware.elf`. The refresh
keeps your `main.c`. Turn on the board and connect J12 and J13, as in
[Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga).
Then build the bitstream:

```sh
make bitstream configs/system.toml
```

Expect a `bitstream:` line. If timing fails, the build writes no bitstream: follow
[Handle a clock or timing failure](fpga.md#2-handle-a-clock-or-timing-failure)
before you continue. Program the FPGA:

```sh
make program configs/system.toml
```

Expect a `PROGRAMMED:` line.
[Find J13's device](uart_upload.md#1-upload-an-application) and replace
`YOUR_DEVICE`. Press and release CPU_RESETN, then upload the application:

```sh
make upload configs/system.toml APP=local/hazard3-app/.pio/build/prism/firmware.elf PORT=/dev/serial/by-id/YOUR_DEVICE MONITOR=1
```

Expect `Uploaded and CRC-verified N bytes; application is starting.`, then
`Hello from Prism!`. LED 0 blinks. Press Ctrl-C to stop monitoring, then return
`configs/duo.toml` to its Base tiles and `configs/system.toml` to its CPU clock:

```sh
git restore configs/duo.toml configs/system.toml
```

## Native CPU reference

The supplied [core manifest](../source/core_tiles/hazard3/core.toml) enables
RV32IMACB with Zbkb, Zcb, Zcmp and Zifencei, U mode and the optional XH3
extensions. B comprises Zba, Zbb and Zbs. The
[`core_uarch_pkg.vh`](../source/core_tiles/hazard3/rtl/packages/core_uarch_pkg.vh)
sets machine CSRs, counters, eight PMP entries and the other CPU parameters. Each
enabled PMP entry matches a naturally aligned power-of-two (NAPOT) region of at
least 32 bytes. Writing the top-of-range (TOR) mode to an unlocked entry turns it off.
[Change the ISA](configuration.md#configure-hazard3) describes the configurable
extensions and privilege mode. The
[Hazard3 documentation](https://github.com/Wren6991/Hazard3/tree/8af992930f71a69b0e06c38734c1094f41a05ca0/doc)
at the pinned revision defines their behavior.

The Prism tile adds these rules:

- The SoC supplies the ROM base as the reset PC and the [hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts) ID as `mhartid`.
- With XH3IRQ enabled, external interrupt input 0 needs
  `csr_write(0xbe0, 1u << 16)` before MEIE; the
  [firmware interrupt setup](firmware.md#3-handle-interrupts) includes this step.
- FENCE waits for the data cache to clean; FENCE.I also invalidates instructions
  before the CPU redirects fetch. Hazard3's fence signals hold execute until the
  tile reports that cache maintenance has completed. An interrupt that arrives
  after a fence request starts waits until the fence completes.
- `mimpid` reports upstream's release version. The tile sets its `eco` field to 0.
- With a write-back data cache, a write-back that RAM rejects is lost without an
  interrupt, and MWBERR is an illegal CSR. The other supplied cores report the loss
  through [memory errors](memory.md#memory-errors). The supplied RAM accepts every write-back.
- An LR/SC reservation covers one [coherence line](configuration.md#change-caches)
  in installed RAM. Another hart's or
  a bus master's access to that line ends it, through the data cache's snoop
  report.
- LR.W and an AMO's read lock their line through the data cache, so other harts
  and bus masters wait for it. The lock lasts until the paired SC.W or AMO write
  reaches the line, or for at most `EXCLUSIVE_HOLD_CYCLES` cycles (16 as supplied,
  in the core manifest's `[microarchitecture]`) without that write. Another data
  access, a fence or a halt ends it sooner. An SC.W after the lock has ended
  takes the lock again and checks the reservation under it.
- LR.W and the AMOs need an address in installed RAM. Elsewhere, including MMIO
  and ROM, LR.W raises a load access fault and an AMO raises a store access
  fault, before any access reaches memory or a device. SC.W there raises a store
  access fault while the hart holds a reservation; without one it fails without
  an access, as it does at any address. `mtval` reads 0.
- The tile ties the CPU's debug request inputs inactive.
