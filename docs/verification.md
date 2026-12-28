# Check a hardware change

You will check and lint your SoC, run its simulation suite and single cases, compare programs with Spike, prove a core's instructions, run programs on several [harts](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts) and compare a gate-level netlist with RTL.

## Before you start

- [Tools and compiler](getting-started.md)
- [Change your hardware](configuration.md)
- [Glossary](glossary.md)
- [Bench lookup](test-catalog.md)

## 1. Check and lint your SoC

Run `check` first, so invalid paths, interfaces and addresses fail before a tool builds RTL:

```sh
make check configs/duo.toml
make lint configs/duo.toml
```

Expect `PASS check:` with your manifest's path and a `Generated inputs:` directory; the [verb table](build-system.md#verbs) lists what `check` rejects.
`lint` elaborates your SoC's synthesis top with Verilator. Expect an `Output:` line and one `Running: verilator --lint-only` line, then nothing more.
Any Verilator warning fails lint: Verilator prints `%Warning` or `%Error` lines and the command ends with a `make:` line.

## 2. Test the part you changed

Pass the manifest of the component you changed. Prism runs only that component's benches, C examples and runners:

```sh
make sim source/soc/peripherals/gpio/component.toml
```

Expect `PASS gpio_tb`, then `Summary: 0 skipped, 0 coverage warnings` and `PASS sim` with the manifest's path.
A core or cache manifest runs [benches with their own entry point](manifests.md#shared-component-keys) on their own, and its other benches inside the tile that its `test_tile` key names.
The [bench lookup](test-catalog.md) gives the manifest that runs each bench, and each peripheral guide's "Test it" section lists the SoC cases for its device.

To run the part's suite and the SoC cases tagged with it in one command, pass your SoC manifest and the part's tag in `COVERS`:

```sh
make sim configs/duo.toml COVERS=uart
```

Expect `PASS uart_tb`, then a `PASS` line for each SoC case tagged `uart`, such as `PASS system_tb case=uart_loader_25`, then `Summary: 0 skipped, 0 coverage warnings` and `PASS sim` with the manifest's path.
[Simulation modes](build-system.md#simulation-modes) lists the tags, how they select cases, and when a tag stops the command.

A bench or [runner](test-catalog.md#runners) can declare an optional tool: Vivado, Spike or a pinned upstream core source.
When that tool is missing, it prints `SKIP` with the tool and how to provide it, and the run continues.
A missing required tool, Verilator or the RISC-V GCC, stops the run with a `make:` line that names it.

## 3. Run your SoC's suite

```sh
make sim configs/duo.toml
```

The suite runs the benches, C examples and runners of every component your SoC installs, then each SoC case whose conditions match your SoC, then a coverage inventory; [Simulation modes](build-system.md#simulation-modes) describes each kind of manifest's suite.
Expect a `PASS` line for each bench and case. Cases that compare programs with Spike print `SKIP` until you [set up Spike](#set-up-spike).
A failure stops the suite with a `make:` line that names the bench or case and its output directory.

### Read the summary

With Spike set up, the suite of `configs/duo.toml` ends with lines like these, where `<n>` is the inventory's warning count:

```text
Summary: 4 skipped, <n> coverage warnings
SKIP WRC: requires 3 harts; SoC has 2
SKIP WRC_fence: requires 3 harts; SoC has 2
SKIP IRIW: requires 4 harts; SoC has 2
SKIP IRIW_fence: requires 4 harts; SoC has 2
PASS sim /path/to/Prism/configs/duo.toml
```

`Summary:` counts the `SKIP` lines printed during the run and the inventory's coverage warnings. Each `SKIP` line follows it again, in order, with its reason; a skipped bench, case or test did not run.
Here the four skips are [litmus tests](#rvwmo-litmus-suite) that need more harts. Without Spike, each program case adds a `SKIP ... needs spike` line.
`PASS sim` means every bench and case that ran passed. Coverage warnings never fail the suite.

The inventory elaborates your SoC's synthesis top, prints the path of `modules.txt`, then one line per gap, and ends with `WARN inventory: <n> warning(s)`. `warnings.txt` beside `modules.txt` repeats them.
It checks names and tags, not what a test exercises or whether it passed: a module counts as covered when a bench named after it, or an enclosing bench declared in its component's `covered_by` table, is in the suite inventory, and a part counts as covered when an applicable case tags the part or its software interface.

- `WARN no dedicated bench for module <name> (<source>)`: the suite inventory has no bench named `<name>_tb` and no reachable bench declared in `covered_by` for `<name>`. Modules from a pinned upstream core source share one line.
- `WARN no applicable SoC case declares coverage of <part>`: no case that applies to your SoC names that peripheral, component slot, fabric or tile in its `covers` tags, or the peripheral's software interface in its `covers_interfaces` tags.

## 4. Run one bench or case

`BENCH` runs every applicable case of one bench in your SoC's suite:

```sh
make sim configs/duo.toml BENCH=ram_tb
```

Expect one `PASS ram_tb` line for each case in the bench's [case table](#change-a-case). `BENCH` also takes a bench's `.sv` path or a bench description.
When several component manifests in your SoC share a standalone bench, `BENCH` runs it once per manifest.
Prism prints the component manifest before each run and includes the SoC manifest when you select the bench through your system manifest.

`CASE` runs one case by name:

```sh
make sim configs/duo.toml CASE=peripheral_pwm
```

Expect `PASS system_tb case=peripheral_pwm` after the bench checks the PWM registers and wrap interrupt through the peripheral clock crossing.
`CASE` searches only the cases that apply to your manifest. Cases limited to one hart, such as `boot`, apply to `configs/base.toml`; [SoC cases](test-catalog.md#soc-cases) gives each case's conditions.

When several benches have a case with the same name, add `BENCH`:

```sh
make sim configs/duo.toml BENCH=core_tile_tb CASE=assembly_lat7/test_alu_fwd
```

Expect `PASS core_tile_tb case=assembly_lat7/test_alu_fwd` once Spike is set up. `BENCH` and `CASE` work the same way with component and system manifests.
Lines that Prism prints name a case as `case=<name>`; lines that a bench prints use `CASE=`, the bench's own parameter.

Use Verilator for component suites. Select `SIMULATOR=xsim` for an individual bench or case that supports Xsim.

## 5. Test your system manifest

```sh
make sim configs/system.toml
```

Prism runs the component suite of any UART bridge and a module inventory, then each `prism_system_tb` case whose fixture matches the system's SoCs, routes and clocks.
Each SoC's own checks come from `make sim` on its SoC manifest ([step 3](#3-run-your-socs-suite)), so run that suite for every SoC in the system. For this system, that is `make sim configs/duo.toml`.
Expect `SKIP prism_system_tb CASE=composition`, `CASE=uart` and `CASE=bridge`, because this system matches none of their fixtures; [system cases](test-catalog.md#system-cases) names the system manifest that runs each.
Then expect the inventory, `PASS prism_system_tb CASE=reset`, a summary and `PASS sim` with the system manifest's path.
The inventory counts the benches of each SoC's suite as well as the system's own. A module without a warning can have its bench in a SoC's suite, which this command does not run.

## 6. Compare programs with Spike

### Set up Spike

Prism builds its reference adapter, `verification/spike_reference.cpp`, against Spike's C++ headers and libraries, so it needs a built Spike source tree and its installed libraries.
Build the revision that CI pins as `SPIKE_REVISION` in [its workflow](../.github/workflows/verification.yml), with its submodules, following the [upstream build steps](https://github.com/riscv-software-src/riscv-isa-sim#build-steps).
Then set two variables in each shell that runs `make sim` or `make benchmark`; without both, Spike cases print `SKIP`:

| Variable | Prism looks for |
| --- | --- |
| `SPIKE_ROOT` | `riscv/processor.h`, `riscv/simif.h`, `riscv/mmu.h`, and `config.h` or `build/config.h` |
| `SPIKE_LIB` | The `riscv`, `fesvr`, `softfloat` and `disasm` libraries, as `.a`, `.so` or `.dylib` |

```sh
export SPIKE_ROOT=/path/to/riscv-isa-sim SPIKE_LIB=/path/to/spike-install/lib
```

Expect the cases that printed `SKIP ... needs spike` to run and print `PASS`.

### Compare one program

C program comparisons run on any on-chip-RAM SoC whose tiles all publish retirement records, such as `configs/base.toml` (one hart) or `configs/duo.toml` (two harts checked under the [RVWMO memory model](#how-the-spike-comparison-works)). Assembly program comparisons run on `core_tile_tb` with one tile, so the examples below use `configs/base.toml`.
They test the core that its `[[tiles]]` block selects: Base, in the supplied file.
To compare your own core, first give it [what the comparison needs](adding-a-core.md#4-add-retirement-reporting), then select its tile.

```sh
make sim configs/base.toml PROGRAM=benchmarks/binary_search.c
```

Expect `PASS system_tb case=binary_search`. Prism links the program into RAM, compares every [retirement record](interfaces.md#retirement-report) with Spike in order, then compares final RAM.
Hardware, compiler and Spike use the ISA in the core's manifest ([change it](configuration.md#1-choose-isa-extensions)).
Base, Singlecycle, Minor and SERV publish retirement records; the Prism Hazard3 tile does not, so it cannot run this comparison.

Run RAM-linked assembly on the tile bench:

```sh
make sim configs/base.toml PROGRAM=verification/programs/single_core/test_alu_fwd.asm
```

Expect `PASS core_tile_tb case=test_alu_fwd`. Loads and stores go through the data cache that the `[[tiles]]` block names; add `BENCH=datapath_tb` to run the core alone.
`PROGRAM` takes C (`.c`) for `system_tb` and assembly (`.S`, `.s` or `.asm`) for the core and tile benches.
On `configs/duo.toml`, a C `PROGRAM` runs on both harts, and Prism [compares each hart with Spike](#compare-several-harts-with-spike).

### Check scheduled machine interrupts

This case needs one hart, the timer, the interrupt controller and two GPIO banks with separate inputs. Add a second GPIO bank to `configs/base.toml` (copy the file first to keep the original):

```toml
[peripherals.gpio_b] # The supplied memory map reserves the gpio_b region and interrupt.
component = "../source/soc/peripherals/gpio/component.toml"
interrupt = "gpio_b"
region = "gpio_b"
connections = { gpio_in = "gpio_b_in", gpio_out = "gpio_b_out", gpio_oe = "gpio_b_oe" }
```

Run:

```sh
make check configs/base.toml
make sim configs/base.toml CASE=interrupt_schedule_lat2_seed1
```

Expect `PASS check:`, then `PASS system_tb case=interrupt_schedule_lat2_seed1`.
The bench changes GPIO inputs on a seeded schedule while firmware arms timer and software interrupts.
Prism's reference adapter replays each interrupt that a retirement record reports, and the bench checks one service per event, machine interrupt priority and [GPIO claim order](peripherals.md#interrupt-controller).
Case names choose RAM latency 2 or 7 and seed 1, 17 or 103. For another seed, [copy the entry](#change-a-case) and change the `seed` values in its `matrix`.

## 7. Run programs on several harts

`configs/duo.toml` has two Base tiles with caches on the coherent `atomic_snoop` fabric.
Its suite runs the programs below as the `coherent_*` [SoC cases](test-catalog.md#soc-cases). They use `RAM_LAT = 3` with the peripherals on their own clock, except `coherent_atomics_ram1_async0`, which repeats the atomics program with `RAM_LAT = 1` and the peripherals on the CPU clock. `CASE` runs one alone; a bench description runs a program at the RAM latency and clock mode you choose.
`verification/configs/hazard3_pair.toml` has two cached Hazard3 tiles,
`verification/configs/hazard3_base.toml` adds a Base tile to them, and
`verification/configs/heterogeneous.toml` has a Base and a Singlecycle tile;
their suites run the same programs with the profile every hart implements.
These programs check their own results. On tiles that all publish retirement records, such as Base, `coherent_parallel`, `coherent_atomics`, `coherent_atomics_tile_clocks` and `coherent_litmus` also boot Spike from the boot service and compare every hart's retirement records and final RAM against the memory model ([Compare several harts with Spike](#compare-several-harts-with-spike)).

### Two-hart shared-memory program

Create `local/bench.toml` with:

```toml
source = "../testbench/soc/system_tb.sv" # Paths are relative to this file.

[parameters]
CASE = '"coherent_program"' # Boot from ROM; hart 0 wakes the other harts through MSIP.
RAM_LAT = 1 # RAM wait in CPU clocks.
```

Run:

```sh
make sim configs/duo.toml BENCH=local/bench.toml PROGRAM=verification/programs/coherent_dual.c
```

Expect `PASS system_tb CASE=coherent_program` with cycle and transaction counts, then `PASS system_tb case=coherent_dual`.
The program checks mutual exclusion, message passing, false sharing and software-interrupt completion on both harts.
Tiles 0 and 1 need line-allocating data caches that their core manifests name in
`integration.data_cache_instance`. A hart without retirement records skips the
entry, stack and halt checks that read them.
Set `RAM_LAT = 3` or `7` to vary RAM timing. Add `ASYNC_PERIPHERALS = 1` to put the peripherals on their own clock, which exercises the interrupt synchronizers and MMIO clock crossing.
To run each hart on its own clock through a [tile clock crossing](interfaces.md#tile-clock-crossing), add `TILE_HALF_PS = "64'h208d0bb8"`: each 16 bits from the low end set one hart's half-period in picoseconds, here 3 ns for hart 0 and 8.333 ns for hart 1 against the 5-ns fabric half-period, and zero keeps a hart on the fabric clock.
To run the DMA controller alone on its own clock, add `DMA_HALF_PS = 15015`, its half-period in picoseconds.

### Uncached tiles

Replace the `[[tiles]]` block of `configs/duo.toml` with two Singlecycle tiles, whose instruction and data paths use the uncached transport:

```toml
[[tiles]]
count = 2
core = "../source/core_tiles/singlecycle/core.toml"
instruction_cache = "../source/caches/uncached/component.toml"
data_cache = "../source/caches/uncached/component.toml"
```

Run:

```sh
make check configs/duo.toml
make sim configs/duo.toml CASE=coherent_handoff
```

Expect `PASS check:`, `BENCH uncached_read_line` and `BENCH uncached_patch_line` rows with `errors=0`, `PASS system_tb CASE=coherent_program CHECK_FIXTURE=0`, then `PASS system_tb case=coherent_handoff`.
Each hart takes a turn writing a 16-byte line and setting a flag. Its peer reads the line or patches a byte and a halfword. Both harts check all 16 bytes.
A tile whose core has cache-side ports, such as Base or Singlecycle, names a component in both cache keys. To remove a cache, name `source/caches/uncached/component.toml`; `false` is accepted only for a core without cache-side ports.

The litmus suite below also runs on these tiles. Return to the Base tiles before [Atomics across harts](#atomics-across-harts), because Singlecycle's default ISA lacks the A extension:

```toml
[[tiles]]
count = 2
core = "../source/core_tiles/base/core.toml"
isa = "rv32imac_zicsr_zifencei"
instruction_cache = "../source/caches/instruction/component.toml"
data_cache = "../source/caches/probed_data/component.toml"
```

### RVWMO litmus suite

[RVWMO](https://docs.riscv.org/reference/isa/v20260120/unpriv/rvwmo.html) is the RISC-V memory model, and a [litmus test](https://docs.riscv.org/reference/isa/v20260120/unpriv/mm-eplan.html#litmustests) is a short multi-hart program whose allowed outcomes the model fixes.
The suite runs on `configs/duo.toml` with either the Base or the uncached Singlecycle tiles:

```sh
make sim configs/duo.toml CASE=coherent_litmus
```

Expect a `LITMUS` histogram for each test that fits the hart count, `PASS system_tb CASE=coherent_program CHECK_FIXTURE=0`, then `PASS system_tb case=coherent_litmus`.
To change RAM timing, create `local/bench.toml` with:

```toml
source = "../testbench/soc/system_tb.sv"

[parameters]
CASE = '"coherent_program"'
CHECK_FIXTURE = 0 # Print the program's reports instead of checking coherent_dual.c.
RAM_LAT = 7
```

Run:

```sh
make sim configs/duo.toml BENCH=local/bench.toml PROGRAM=verification/programs/coherent_litmus.c MAX_CYCLES=30000000
```

Expect the same histograms and `PASS system_tb case=coherent_litmus`. `MAX_CYCLES` raises the simulated-cycle limit from 5,000,000.

Two harts run CoRR, CoWR, CoRW, CoWW, MP, SB, LB and fenced 2+2W; WRC needs three harts and IRIW four, and each has a fenced variant.
A test that needs more harts prints `SKIP` with the count it requires; set `count = 4` to run every test.
In each histogram, `samples` must be 256 and `forbidden` must be zero.
`relaxed` counts the weak outcome that RVWMO permits, and any count passes: MP `(1,0)`, SB `(0,0)`, LB `(1,1)`, WRC `(1,1,0)` and IRIW `(1,0,1,0)`. The fenced variants reject these outcomes.
The `_line` variants place both words in one cache line.

| Histogram | Tuple, in digit order | Bin encoding |
| --- | --- | --- |
| CoRR | Two reader values | Base 3 |
| CoWR | Writer's following read | Read value |
| CoRW, CoWW | Read or peer read, final location | Base 3 |
| MP, including `_line` | Flag read, data read | Binary |
| SB, LB, including `_line` | Hart 0 read, hart 1 read | Binary |
| 2+2W_fence | Final x equals 2, final y equals 2 | Binary |
| WRC | Relay x, final reader y, final reader x | Binary |
| IRIW | Hart 2 x/y, hart 3 y/x | Binary |

For example, MP bin 2 means `(1,0)` and IRIW bin 10 means `(1,0,1,0)`.

### Atomics across harts

The atomics case needs a core with the A extension whose manifest declares `shared_memory_atomics`, such as Base in `configs/duo.toml`:

```sh
make sim configs/duo.toml CASE=coherent_atomics
```

Expect a `BENCH` row with `errors=0` for each workload, `PASS system_tb CASE=coherent_program CHECK_FIXTURE=0`, then `PASS system_tb case=coherent_atomics`.
Every hart updates shared counters with AMOADD, LR/SC, an AMOSWAP spinlock, AMOMIN, AMOMAX and AMOOR; each checksum is a counter's final value.
The `amoadd_vs_store` and `lr_sc_vs_store` rows race plain stores from hart 1 against hart 0's atomics and count unexpected values that hart 1 reads back, so their checksum must be zero.
The `sc_after_peer_store` row orders a store from hart 1 between hart 0's LR and SC. Expect the SC to report failure and the word to retain hart 1's value.
To contend on four harts, set `count = 4` ([tile count](configuration.md#3-change-the-tile-count-or-fabric)).

### Compare several harts with Spike

The `multihart_*` [SoC cases](test-catalog.md#soc-cases) start every hart at the RAM base and compare each hart's retirement records with Spike. They need [Spike](#set-up-spike) and cores that publish retirement records:

```sh
make sim configs/duo.toml CASE=multihart_litmus
```

Expect `PASS system_tb case=multihart_litmus`.
`multihart_litmus` runs the [litmus suite](#rvwmo-litmus-suite) with 32 iterations per test, `multihart_atomics` runs the [atomics program](#atomics-across-harts), and `multihart_memory` sums partial results that each hart publishes.
Spike steps harts in the order their records retire, takes each shared-RAM load value and SC result from the RTL, and Prism checks those values against the stores visible to that hart ([how](#how-the-spike-comparison-works)).
A failure names the hart, its retirement order and PC, the address and the value it loaded.

## 8. Compare a netlist with RTL

Gate-level simulation (GLS) runs a case on RTL and on the netlist that Vivado or Quartus builds, then compares them.
Scalar SoCs such as `configs/base.toml` support all three boundaries (`core`, `tile` and `soc`); [tile arrays](glossary.md) such as `configs/duo.toml` support the SoC boundary (`BOUNDARY=soc`, C `PROGRAM` runs and `system_tb` RAM cases such as `multihart_memory`) and skip `core` and `tile` views in suite runs.
To test your own core at the `core` or `tile` boundary, first give it [what its boundary needs](adding-a-core.md#5-synthesize-the-core-alone), then keep its tile selected in a scalar SoC while you run those commands.
With `TOOLCHAIN=vivado` (such as `PLATFORM=nexys_video`), GLS needs Vivado and Xsim on `PATH`. With `TOOLCHAIN=quartus` (such as `PLATFORM=axc3000`, Agilex families only), GLS needs Quartus Prime Pro (`quartus_sh` on `PATH` or `QUARTUS_SH`) and Questa with precompiled Altera primitive libraries (`vlib`, `vlog` and `vsim` on `PATH` or selected through `QUESTA_BIN`; [install the tools](getting-started.md#2-install-the-tools)).

### Run one case

```sh
make gls configs/base.toml BENCH=system_tb CASE=unchecked_memory NETLIST=functional PLATFORM=nexys_video
```

Expect `PASS system_tb CASE=unchecked_memory` when the traces and every word of final RAM agree, as [What GLS compares](#what-gls-compares) describes, then `Gate-level summary: 1 passed, 0 failed, 0 skipped`.
The bench loads the program and reads final RAM through the [RAM debug port](interfaces.md#physical-ram-debug-port), so a program change reuses the SoC netlist.
`system_tb/unchecked_memory/REPORT.md` in the printed output directory gives the compared cycles, whether retirement records were compared and any failure.
GLS keeps the exported netlist and timing data compressed. If those files go missing
or change, GLS exports them again from the matching checkpoint.

With the supplied caches, as in `configs/base.toml`, synthesis also runs a structural audit. It checks that the CPU reaches RAM and the system bus only through registered cache requests, and that reset release drives no CPU data, enable or synchronous reset pin.
A failing audit prints `Warning: synthesis audit failed:` with the failing check and the directory of its timing report; `REPORT.md` repeats it.
GLS still compares the traces and final RAM, but `make synth` and `make route` stop at the same failure.

### What GLS compares

Each gate-level bench records a trace of the signals below on every CPU cycle. Prism runs the bench on RTL and on the netlist for the same number of cycles, compares the two traces, then compares the final RAM images word by word.

| Bench | Traced signals |
| --- | --- |
| SoC, `synthesis_top_tb` | `halted`, the RAM word that the debug port reads as it steps through RAM one word per cycle, and every peripheral output port declared by your SoC manifest |
| Tile, `tile_synthesis_top_tb` | Instruction and data requests with their addresses, write data and masks while enabled, halt and flush, and any retirement records that the core keeps in synthesis |
| Core, `core_synthesis_top_tb` | The core's memory requests and controls, including `data_lock`, and any retirement records that the core keeps in synthesis |

The supplied cores leave retirement records out of synthesis, so GLS compares their netlists without them.
GLS then misses a wrong register value that the program overwrites before it reaches a traced signal or RAM. To check a result, have your program store it to RAM.

Prism compares the traces and RAM images one hexadecimal digit at a time. A digit that is `x` or `z` in the RTL run matches any netlist value; an unknown netlist digit where the RTL value is known is a mismatch.
Peripheral outputs run on the peripheral clock, so they are compared as a sequence of values: the same initial value, the same values in the same order and the same number of changes. The first change can come at any cycle offset, and each later change can shift from the previous offset by up to four CPU cycles. Every other traced signal must match on every cycle.

A pass shows that the netlist matches RTL for this program and these signals. `NETLIST=functional` and `NETLIST=routed` simulate without delays; `NETLIST=timing` adds the routed delays.

### Run the suite or your program

```sh
make gls configs/base.toml NETLIST=routed PLATFORM=nexys_video
```

Expect a `PASS` or `SKIP` line for each case of the simulation suite, then `Gate-level summary:` with the passed, failed and skipped counts.
A case without a netlist view prints `SKIP` with the reason; [gate-level benches](test-catalog.md#gate-level-benches) lists the views.
A heterogeneous tile array whose shared ISA excludes every suite RAM case skips all suite cases; pass `BOUNDARY=soc` or a C `PROGRAM` for an explicit SoC netlist comparison.
With `BOUNDARY=soc`, the default program sends two bytes through the UART selected by the
[`uart` bench role](manifests.md#bench). If that role is unbound, it uses the boot service's UART.
For a SoC without either, select a RAM program with `PROGRAM`.
Add `BENCH` to run one bench's cases, or `PROGRAM` for your own source: C selects `system_tb` and assembly the tile bench, and `BENCH=datapath_tb` selects the core bench. An explicit `BOUNDARY`, `BENCH`, `CASE` or `PROGRAM` that skips every selected case fails.
`CYCLES` fixes the comparison window and `MAX_CYCLES` changes the timeout.

### Choose a netlist mode

| `NETLIST` | Netlist | Delays |
| --- | --- | --- |
| `functional` | Post-synthesis | None |
| `routed` | Routed | None |
| `timing` | Routed | From the Standard Delay Format ([SDF](https://docs.amd.com/r/en-US/ug900-vivado-logic-simulation)) file |

`TOOLCHAIN=vivado` defaults to `NETLIST=timing`; `TOOLCHAIN=quartus` defaults to `NETLIST=routed` and does not offer `NETLIST=timing`.
A timing comparison passes when routed setup and hold slack are nonnegative, Xsim reports a successful SDF annotation, traces and final RAM agree, and Prism finds no timing violations in the Xsim log.
A Quartus comparison runs `NETLIST=routed` or `NETLIST=functional` in Questa and passes when traces and final RAM agree.
A core bench that gets same-cycle responses from RTL outside the netlist has no timing view: expect an error about the missing continuous timing netlist, and use `NETLIST=routed` or the tile or SoC bench.

`BOUNDARY` runs the supplied diagnostic program at one [hardware boundary](build-system.md#hardware-boundaries) instead of the suite:

```sh
make gls configs/base.toml BOUNDARY=tile NETLIST=routed PLATFORM=nexys_video
```

Expect `Gate-level summary: tile passed` when traces and final RAM agree.
The diagnostic program uses registers x1–x15 only, so RV32E cores run it, and it sizes its test region from the `ram_bytes` of your SoC's memory map.
It needs at least 2 KiB of RAM; with less, its assembly stops with `gate_level.S needs at least 2 KiB of RAM`.
To run your own RAM-linked assembly at the boundary instead, add `PROGRAM=` with its `.S`, `.s` or `.asm` path.
If a timed run misses setup, add `EFFORT=max`. If timing passes and the simulations differ, keep the boundary, `GOAL` and `EFFORT` and compare with `NETLIST=routed`, which reuses the routed checkpoint.
See Base timing GLS in [known issues](roadmap.md#known-issues), and the [FPGA workflow](fpga.md) for board clocks and pins.

## Prove a core's instructions

`make sim` runs the programs you give it. With a core manifest, `make prove` searches for a program that your core executes wrongly.
A solver chooses every instruction word, load value, wait cycle and interrupt, and each retired instruction is compared with [riscv-formal](https://github.com/YosysHQ/riscv-formal)'s models of RV32I, M and C.
The search covers a fixed number of cycles after reset, so run it after you change decode, the ALU, forwarding or stalls, and keep simulation for whole programs.

Get the revision of riscv-formal and the tools that [Getting started](getting-started.md#2-install-the-tools) names, set two variables, then pass a core's manifest:

```sh
export RISCV_FORMAL=/path/to/riscv-formal SBY=/path/to/oss-cad-suite/bin/sby
make prove source/core_tiles/singlecycle/core.toml
```

Expect a `PASS` line for each check, then `PASS prove:` with the number of checks and cycles.
`JOBS` limits how many checks run at once.
While you edit the RTL, run one check with `CASE`; an unknown name lists the valid ones:

```sh
make prove source/core_tiles/base/core.toml CASE=insn_add
```

Expect `PASS insn_add`, then `PASS prove: 1 of 76 checks`.

| Check | What holds for every program |
| --- | --- |
| `insn_<name>` | One instruction's result, next PC, memory access and trap match the model |
| `reg` | An instruction reads the last value written to its source registers |
| `pc_fwd` | Each instruction starts at the next PC of the one before it |
| `ill` | The all-zero encoding traps and writes nothing |
| `bus_imem`, `bus_dmem` | Retired encodings and load values match what the fabric returned and what older stores wrote |
| `liveness` | Another instruction retires after each one, when no beat waits more than one cycle and no WFI runs |

### Read a failure

A failing check prints its rule and a program that breaks it. This is `insn_lb` on a Singlecycle core whose LB fills the upper bits with zeros:

```text
FAIL insn_lb (3 s)
  Rule: the core and the model agree on this instruction. This program breaks it:
  80000000  csrwi mie,8
  80000004  wfi
  80000008  lb x16,55(x0)                 -> x16 = 00000080; reads 80000000 at 00000034 (bytes 1000)
  The model expects: x16 = ffffff80; reads 80000000 at 00000034 (bytes 1000)
  Waveform: <output directory>/riscv-formal/cores/prism/checks/insn_lb_ch0/engine_0/trace.vcd
```

Each line is one retired instruction: its PC, its assembly, its operands and, after `->`, its effects. The check fails at the last one; the others lead to it.
A memory effect gives the aligned word and a mask of the bytes that the instruction uses.
Multiply and divide results come from the [stand-ins](#what-a-proof-leaves-to-simulation), so they differ from the products and quotients that the RTL computes.
The waveform also holds the wait cycles and interrupts that the solver chose, and every signal of the core.
The next `make prove` with the same output directory deletes it, even for another `CASE`. Copy a waveform that you want to keep, or give the next run its own `OUTPUT`.

`TIMEOUT` means that the solver found no answer within an hour. `ERROR` means that the check did not run to an answer, and the next line gives the cause or the log.

### What a proof leaves to simulation

- Whatever needs more cycles than the proof covers. When no instruction can retire in time, `bus_imem` and `bus_dmem` pass; every other check stops with `ERROR`, and the proof fails. Any other case that cannot happen in time stays unchecked, and its check passes. On Base, a trap handler starts in time and an interrupt handler does not. On SERV, a load, store, branch, jump, shift, compare or fence fills the time alone, so no check reads a register that one of them wrote or the memory that a store changed. A right shift by more than 9 places does not finish in time.
- The results of instructions without a model: the A extension, CSR instructions, FENCE, FENCE.I, ECALL, EBREAK, MRET, WFI and illegal encodings other than zero. The programs contain them, so every other instruction is checked before and after them.
- Whether and when the core takes an interrupt, what a trap or interrupt writes to CSRs, such as its cause and return address, and the addresses that traps, interrupts and MRET jump to.
- The address of the first instruction after reset.
- How the core uses the bus: reads that no instruction asked for, repeated accesses, and requests that change before they complete.
- Bus errors: every fabric beat succeeds.
- Caches, coherence and memory ordering between harts: the supplied proofs use tiles without caches. The transports in those tiles ignore the [probe](interfaces.md#core-and-cache-channels) that a core sends before each data access, so no check compares it with the access. The [cache proof](#prove-data-cache-snoop-responses) checks a data cache's answers to other harts.
- Multiplier and divider arithmetic. The proof replaces both units with [stand-ins](../source/core_tiles/base/checks/stand_ins) that keep their handshakes, finish every divide after one held cycle and compute simpler functions; `multiplier_tb` and `divider_tb` check the arithmetic.

### Prove your own core

Your core needs [retirement records](interfaces.md#retirement-report) with `rs1_value` and `rs2_value`.
Put a reporter that synthesis leaves out under `` `ifdef PRISM_RETIREMENT_RECORDS``, which is defined for a proof.
Then add this to its `core.toml`:

```toml
[proof]
cycles = 10
```

`cycles` is how long after reset each check looks. If your core cannot retire the checked instruction by then, the check prints `ERROR` and the proof fails.
If it can, slower cases of the same check stay unchecked and the check passes, so leave room for:

- several instructions, so that the ones before the checked instruction can stall it, forward to it or trap;
- the slowest operands of your slowest instruction.

The smallest value at which `CASE=insn_add` does not print `ERROR` is the cycle in which your core can first retire an instruction. Add the cycles of what should fit around it.
`liveness` needs that first retirement in the first two thirds of `cycles` and prints `ERROR` otherwise.
A larger value takes the solver longer. Base first retires in cycle 7 and uses 14. SERV, which works on one bit per cycle, first retires in cycle 39 and uses 80.

Two more keys keep the proof small enough to finish:

- `tile` names a tile manifest with [uncached transports](glossary.md), for a core whose `test_tile` has caches.
- `stand_ins` names a directory with replacements for the core's multiplier and divider files. A core with the M extension needs it. Each replacement has the name and the ports of a file that the manifest lists or that a file in another directory includes, and returns the function that riscv-formal's models expect, as [Base's](../source/core_tiles/base/checks/stand_ins) do.

Run `make prove` with your core's manifest and expect `PASS prove:`.
With more than one retirement lane, the pinned `bus_dmem` check reads lane 0's
data for every lane. It can reject a correct load or accept an incorrect one
on another lane.

## Prove data-cache snoop responses

Check that a small data cache supplies current data to a peer and drops invalidated lines, including while its own refill is waiting.

### Before you start

- [Install the proof tools](getting-started.md#2-install-the-tools)
- [Coherent bus](interfaces.md#coherent-bus)

### Run the checks

With `SBY` set to the pinned SymbiYosys executable, run:

```sh
make prove source/caches/probed_data/component.toml
```

Expect `PASS bmc`, `PASS cover` and `PASS pair_cover` in any order, then `PASS prove: 3 of 3 checks`. The command requires the proof tools. On failure, the output names the log and shows the failing assertion or unreached cover when available. An assertion counterexample also gives a waveform path.

### What the checks cover

The bounded check examines 14 cycles after reset with one MESI data cache, two sets, one way, eight-byte lines and one queue entry. It models two conflicting RAM lines, aligned word accesses, two varying bits per word and successful memory beats. The cover task reaches dirty snoop responses, a refill waiting for its first beat, a queued store, a granted lock and the other scenarios in the [test catalog](test-catalog.md#formal-checks).

The pair task finds a run in which two small caches on the snooping fabric reach a dirty supplier and checks assertions along that run. The fixtures drive the cache interfaces directly. Reservations inside a core, error responses and memory ordering between harts need separate verification.

## Measure a benchmark

`make benchmark` runs the C workloads in `benchmarks/` on an on-chip-RAM SoC, compares each with Spike and reports the instructions and cycles of hart 0's measured region.
It accepts both scalar SoCs such as `configs/base.toml` and [tile arrays](glossary.md) such as `configs/duo.toml` (rejecting external-memory SoCs), and needs the [Spike setup](#set-up-spike) for the retirement-stream comparison:

```sh
make benchmark configs/base.toml PROGRAM=benchmarks/matrix_multiply.c
```

Expect `PASS matrix_multiply:` with its instruction count, cycle count and IPC, then `Results:` with the path of `REPORT.md`.
`results.json` and `results.csv` sit beside it, and `runs/<workload>/` holds each workload's inputs and comparison.
Omit `PROGRAM` to run every RAM workload in `benchmarks/`; the command prints `SKIP benchmark` for `parallel.c`, an application the boot service runs, whose suite case is `coherent_parallel`.
`MAX_CYCLES` and `MAX_INSTRUCTIONS` raise the simulated-cycle limit and total Spike record limit across all harts from 5,000,000 each.

A workload passes when its own result check stores the pass signature and its retirement records and RAM outside `.unchecked` match Spike (under the [RVWMO memory model](#how-the-spike-comparison-works) on several harts).
On several harts, hart 0 runs `benchmark_main()` while each secondary hart calls `benchmark_hart(unsigned hart)`—whose weak default returns immediately—and halts after returning; Spike checks every hart's retirement records.
The measured region runs from `benchmark_start` up to `benchmark_end` on hart 0; its cycle count includes both labels' retirement cycles. Initialize inputs before the region and check a deterministic result after it.

Any on-chip-RAM SoC whose tiles all publish retirement records gets the instruction, cycle and IPC results with any caches.
`results.json` also has `region_i_stall_cycles`, `region_d_stall_cycles` and `region_redirect_cycles`.
The bench counts these from signals inside hart 0's tile, so each count needs a probe define from the manifest that owns those signals on slot 0: the core's `integration.defines`, or the selected cache entry point's `entrypoints.<entry>.integration.defines`. Without its define, a count is `null`:

| Define | Supplied in | Signals the bench reads | Counts |
| --- | --- | --- | --- |
| `PRISM_PROBE_TILE_CHANNELS` | Base, Singlecycle, Minor | The tile's `icache_if` instance `fetch` and `dcache_if` instance `data` | Instruction stalls; data stalls without the next define |
| `PRISM_PROBE_BASE_PIPELINE` | Base | The tile's datapath instance `core` | Data stalls and redirects |
| `PRISM_PROBE_DCACHE_CAPTURE_MISS` | `probed_data`, `nonblocking_data` and `live_data` | `capture_miss` in the data cache instance that the core manifest's `integration.data_cache_instance` names, high on the edge a demand miss captures its line | Load and store misses in Base's counter profile |

When any tile omits retirement records, such as Hazard3, or with `ARGS=--counters`, the command skips Spike and measures hart 0's region with `mcycle` and `minstret` deltas, which include the counter reads.
It clears each selected workload's saved comparison, metrics and RAM dump before building the simulator.
It runs each workload once, checks its status word and nonzero counts, and writes `results.json`. Compare counter results only with other counter results.
When slot 0 uses Base's tile, the counter result adds a `profile` record: data stalls, loads, stores, load and store misses, and fabric beats in the same region.
Its `load_misses` and `store_misses` need `PRISM_PROBE_DCACHE_CAPTURE_MISS` from slot 0's data cache; with the uncached transport, the record omits them.

## Profile stalls and compare runs

Record a [performance profile](glossary.md#prism-terms) for each hart during one simulation.

### Before you start

- [Install the tools](getting-started.md)
- [Measure a benchmark](#measure-a-benchmark)
- [Simulate an application](firmware.md#2-simulate-an-application)

### 1. Record a profile

Add `PROFILE=1` to a benchmark or application run. Base, Singlecycle and Hazard3
supply simulation probes. Hart 0 must have a probe. Each other hart with a probe
uses the same measurement window. The probes add no logic to the FPGA design.
Set `PROFILE_TRACE` to the maximum number of rows to keep per hart.

```sh
make benchmark configs/base.toml PROGRAM=benchmarks/matrix_multiply.c PROFILE=1 PROFILE_TRACE=1000
```

Expect `Performance profile:` with the path to `profile.json`. With a trace
limit, `cycles.csv` sits beside it and starts at the first measured cycle.
The summary still counts the whole window. Its `trace.truncated` field says
whether the trace reaches the last measured cycle.

For a tile array, build and run an [application](firmware.md#2-simulate-an-application).
The greeting lets the simulation finish while the boot service parks the other hart.

```sh
make -C examples/standalone SOC=configs/duo.toml
make sim configs/duo.toml APP=examples/standalone/build/program.elf EXPECT='Hello from an independent firmware project!' PROFILE=1 PROFILE_TRACE=1000
```

Expect one `profile.json` for both harts. The top-level counts and `cycles.csv`
belong to hart 0. Each entry in `other_harts` gives the hart number, counts
and optional trace path, such as `cycles.csv.hart1`. Check `profile_probe` in
each tile's configuration to see which harts contribute.

#### Compare cache misses with Belady OPT

Add `CACHE_OPT=1` to a profiled benchmark or application simulation.

```sh
make benchmark configs/base.toml PROGRAM=benchmarks/matrix_multiply.c PROFILE=1 CACHE_OPT=1
```

Expect a `cache_opt` section in `profile.json` and a cache table in the HTML
report. Each allocating cache has its own entry. Unfinished hooks report
`unavailable`. Ordinary profiles omit the probe.

The probe covers the full simulation, including warm-up, independently of the
cycle window and `PROFILE_TRACE`. To supply the statistics, fill in these hooks.

1. Observe each cache in [system_tb_cache_probe.svh](../testbench/soc/system_tb_cache_probe.svh).
   Count a held request once. Distinguish a queued store from its drain, and
   preserve the order of invalidations.
2. Store those events in [CacheTrace](../verification/cache/cache_trace.hpp)
   and [its record method](../verification/cache/cache_trace.cpp).
3. Return counts and example decisions from
   [belady_opt.cpp](../verification/cache/belady_opt.cpp) using the
   [result fields](../verification/cache/belady_opt.hpp).

Compare the same reference stream, initial contents, geometry, allocation rules
and invalidations. The difference between observed and optimal misses counts
avoidable misses under those conditions. An eviction example shows the two
victims and when each is needed again. One decision may affect several later
misses. A different execution can change the reference stream or snoop order.

### 2. Compare profiles

Pass the printed JSON path to the report script to create a standalone HTML file.

```sh
python3 scripts/profile_report.py /path/to/profile.json --output profile.html
```

Expect `Profile report:` with the path to `profile.html`. To compare runs, keep
the first summary before reusing its output directory. Repeat the run after
a hardware change and pass both paths to the script.

```sh
python3 scripts/profile_report.py /path/to/first/profile.json /path/to/second/profile.json --output local/profile.html
```

Expect `Profile report:` with the path to the HTML file. Open it to see each
hart's cycle counts and share of the window for each cause. Each hart uses
the same hart number in the first run as its baseline. The report shows
cycle deltas when the workload and measurement boundaries match.
The report reads version 1 summaries as same-cycle measurements. It omits primary
deltas between runs that use different attribution methods.

### Measurement windows

| Run | First measured cycle | Last measured cycle |
| --- | --- | --- |
| `benchmark` with Spike | Retirement of `benchmark_start` | Retirement of `benchmark_end` |
| Counter benchmark | Cycle after the start `mcycle` read executes | Cycle when the end `mcycle` read executes |
| `sim APP=... EXPECT=...` | Hart 0's first retirement in installed RAM | Last rising edge at or before UART and pin completion |
| `sim APP=...` without `EXPECT` | Hart 0's first retirement in installed RAM | Retirement of hart 0's terminal masked WFI |

Base uses `ARGS=--counters` for counter benchmarks and samples counter reads
as they enter EX. Hazard3 uses counters by default and samples the execute
event that drives `minstret`.

The benchmark retirement profile includes the end marker's edge in its
`retiring` count. The benchmark's instruction total excludes that marker.
Application profiles include any ROM trap handling after the window opens.
The application bench still checks its usual completion condition. On a
multi-hart SoC, hart 0 sets both boundaries. Each hart counts its own rising
clock edges in that interval, including time in the boot service. A peer's
`start_pc` is its fetch address at its first measured edge.
The summary records the workload identity, core and cache settings, fabric,
clock, hart and first and last cycles. Cycle 1 is the first rising edge after
hart reset releases.

### Compare cycle savings

Pass two or more profiles of the same binary and measurement window to
`scripts/profile_report.py`. Expect a chart above the tables. Choose a
reference and select a row. Positive savings mean the selected run took
fewer cycles. Each group holds one binary, hart and window definition.
Groups with only one run appear in the tables alone.

When runs share a configuration name, the chart and reference menu show
the core and cache settings that differ for the selected hart. For example,
if only the predictor changes, the labels include `PREDICTOR=bimodal` and
`PREDICTOR=none`. Cache settings include the channel, such as `data.DWAYS=4`.

The chart uses same-cycle counts if any run in the group lacks bubble tags.
Front end combines fetch and recovery. Data combines memory, MMIO and store
queue waits. Select a row to see the individual causes. Use the totals for
cross-core comparisons because cores can classify overlapping waits differently.

### Cycle attribution

`primary` counts each measured cycle once. A retirement always counts as
`retiring`. On an empty retirement slot, Base follows the [bubble](glossary.md#prism-terms) back to the
stage and cycle that created it. A held stage keeps its tag. A redirect
replaces the tags of the slots it discards. An occupied stage that cannot
advance creates a bubble each time the next stage drains.

For example, a load-use dependency can insert an empty slot behind a load.
If the load misses, the empty slot waits behind it. The memory wait accounts
for the cycles when MEM cannot send the load to WB. Once the load retires,
the empty slot behind it counts as `dependency`, even if the interlock has cleared.

Singlecycle holds one instruction until it retires and uses the active
cause on each edge. Hazard3 counts retirement in execute.
A dependency, multiply, divide or fence can
block retirement on the same edge. A data response wait points back to the
cycle when the CPU issued the address. If a redirect leaves decode empty,
the gap points back to the accepted redirect until target instructions arrive.
Several stalled cycles can share the same origin. Hazard3 uses the fetch
bus address for `fetch_pc` and the executing instruction's PC for `retire_pc`.

`same_cycle` counts retirement first, then the first active cause in the table.
`active` counts every observed cause, including those on retirement edges.
`overlap_cycles` counts edges with two or more active causes. `unknown` marks
a slot with no identified cause in the corresponding view. A cause can
start before the measurement window and reach retirement inside it.

| Cause | Observation |
| --- | --- |
| `fence` | A fence waits for maintenance, stops fetch or blocks younger work or trap entry |
| `store_queue_wait` | Queue capacity, partial forwarding overlap or a drain before uncached access, maintenance or acquiring a line lock |
| `mmio` | Enabled data access in the MMIO window waiting for its response |
| `data_access` | Other enabled data access waiting for the cache or fabric, or an atomic waiting for its line lock |
| `atomic_execution` | Atomic sequencing between memory responses, including result preparation |
| `multiply` | Hazard3 waits for an iterative multiplication |
| `divide` | Division or remainder holds the instruction in execute |
| `recovery` | Trap entry, or a pipeline redirect and its refill after a branch, jump, fence or MRET |
| `dependency` | Register use interlock or CSR ordering holds decode |
| `fetch` | Base or Singlecycle waits for a lookup or split instruction, or Hazard3 lacks a complete instruction in decode |
| `sleep` | WFI or a blocking sleep instruction waits for wakeup |
| `microcode` | A nonfinal step of a Hazard3 multi-operation instruction advances |

`downstream` counts request edges with `wait` asserted for instruction,
non-MMIO data and MMIO beats on the measured hart's fabric interface, plus atomic line-lock
waits. `data_clean_wait` counts every cycle a clean awaits acknowledgement,
including cycles that overlap useful work. [Base FENCE](cores.md#non-blocking-fence)
can retire during that wait. A beat can belong to a refill, a queue drain or
another outstanding operation at the same time as the primary cause. Use the concurrent counts or
cycle trace to check which conditions coincide. The `store_queue_probe`
fields distinguish an unavailable probe from a cache with queue depth zero.
Cycle trace PCs are hexadecimal. A blank retirement PC marks an edge without
retirement. The `active` and `downstream` lists use `|` between conditions.
For a tagged bubble, `origin_stage` identifies fetch, decode, execute or memory
(`ORIGIN_IF`, `ORIGIN_ID`, `ORIGIN_EX`, `ORIGIN_MEM`). Look up `origin_cycle`
in the `cycle` column to see what happened then. Several slots can be flushed
on one edge. The origin fields are blank on retirement and for untagged slots.

### Profile another core

A core can keep its simulation signals in one
[probe file](../source/core_tiles/base/rtl/observation/core_performance_probe.svh).
The [core manifest](manifests.md#core-components) advertises
`performance_profile` and supplies `PRISM_PROBE_PERFORMANCE`.
The SoC bench includes `core_performance_probe.svh` from the core's include path.
Use `PRISM_PROFILE_TILE` for the tile, `PRISM_PROFILE_BUS` for its fabric port
and `PRISM_PROFILE_UARCH` for its core package. Set the sampler's `HART` to
`PROFILE_HART`. Connect `reference_window` to `profile_window[0]`, `window` to
`profile_window[PROFILE_HART]` and `published` to `profile_published[PROFILE_HART]`.

Connect the [sampler](../testbench/soc/system_tb_performance.svh) to the hart
clock, reset, retirement and issue events, PCs and observed waits. Tie
`bubble` to `performance_profile_pkg::NO_GAP` for same-cycle attribution.
For bubble tracking, set `TRACK_BUBBLES=1` and supply a `bubble_t` for the
slot at retirement. Use the core's own advance, hold and flush decisions to
move tags. Set `DIRECT_ORIGINS=1` if a cause can block retirement on its own
edge. The corresponding `active` bit must be set on that edge. Keep the
probe in the testbench so upstream RTL stays unmodified.

## Which check for which change

| Change | Check |
| --- | --- |
| Paths, addresses, routes, clocks | `make check` |
| RTL syntax and elaboration | `make lint` |
| One component's behavior | `make sim` on its manifest ([step 2](#2-test-the-part-you-changed)) |
| Anything inside a SoC | `make sim` on your SoC manifest ([step 3](#3-run-your-socs-suite)) |
| SoC composition, routes, UART bridges | `make sim` on your system manifest ([step 5](#5-test-your-system-manifest)), and on each of its SoC manifests for the SoC's own checks |
| Instruction execution | `PROGRAM` on `configs/base.toml` ([step 6](#6-compare-programs-with-spike)) |
| Decode, ALU, forwarding, stalls and next PC of a core | `make prove` on its core manifest ([prove a core's instructions](#prove-a-cores-instructions)) |
| Cache snoop responses | `make prove` on the cache manifest ([cache proof](#prove-data-cache-snoop-responses)) |
| Coherence and shared memory | The coherent cases ([step 7](#7-run-programs-on-several-harts)) |
| Applications and the boot service | `make sim` with `APP` ([application simulation](firmware.md#2-simulate-an-application)) |
| Synthesized logic | `make gls` ([step 8](#8-compare-a-netlist-with-rtl)) |
| Board clocks and pins | The [FPGA workflow](fpga.md) |
| Performance | `make benchmark` ([measure a benchmark](#measure-a-benchmark)) |

## Find the first failure

`lint`, `sim`, `gls` and `benchmark` print `Output:` with their output directory before they run. Each bench or case keeps its logs beneath it, and a failing stage prints `FAILED: <stage>; see <log>`.
`check` prints `Generated inputs:` with the directory of the files it generates.

A Spike comparison failure names the case, the program and the first differing retirement record or RAM word, and points to `inputs/<program>/`.
That directory holds `failure.json`, with the mismatch and the matching records before it, and `rtl.log` and `spike.log`.
Check the PC, the encoding, byte lanes, repeated records and missing records before changing execution logic.
A final-RAM difference after a matching record stream points toward memory visibility or cache cleanup.

A litmus failure prints `FIRST_FAILURE` with the test, iteration and outcome, and `SAMPLE` lines with each hart's cycle window and reads.
Set `TRACE_START` and `TRACE_CYCLES` in your bench description to print retirement events around that window, then rerun the same source.

| Message | Meaning |
| --- | --- |
| `make: sim: no applicable CASE=<name>` | No case has that name, or its conditions do not match your manifest. [SoC cases](test-catalog.md#soc-cases) and [core tiles](test-catalog.md#core-tiles) list names and conditions |
| `make: Another action is using <directory>` | Another command is writing that output directory; wait for it, or set `OUTPUT` on verbs that accept it |
| `SKIP <bench> case=<name>: needs spike` | Prism cannot find the Spike headers and libraries; see [set up Spike](#set-up-spike) |

## Change a case

A case table is the `<bench>.toml` file beside a bench. Each `[[cases]]` entry holds a case's bench parameters, plusargs, programs, `when` conditions and `covers` tags.
An entry with a [`matrix`](manifests.md#bench) is one case for each combination of its values: the entry named `uart_loader_<cpu.mhz>` is `uart_loader_25` and `uart_loader_50`.
The suite and `BENCH` run every case whose `when` conditions match your SoC. [Bench keys](manifests.md#bench) describes every key.

To change a SoC case, copy its entry from `testbench/soc/system_tb.toml` into a bench description, rewrite its paths relative to the new file, and name the case with the top-level `case` key. For an entry with a `matrix`, use one expanded name, or omit the key to run every combination that applies.
Create `local/bench.toml` with:

```toml
source = "../testbench/soc/system_tb.sv"
case = "code_visibility" # The case that BENCH runs.

[[cases]]
name = "code_visibility"
case = "application" # The bench's CASE value: restart into an uploaded application.
plusargs = ["EXPECT=VISIBILITY PASS", "TIMEOUT_MS=30"]
[cases.parameters]
ASYNC_PERIPHERALS = 0 # 1 in the supplied entry; 0 runs the peripherals on the CPU clock.
[cases.when]
boot_service = true
devices = ["uart", "irq"]
[[cases.programs]]
name = "rom"
kind = "loader" # Builds the boot service.
parameter = "ROM_IMAGE"
[[cases.programs]]
name = "app"
kind = "application"
source = "../verification/programs/code_visibility.c" # ../../ in system_tb.toml.
parameter = "RAM_IMAGE"
```

Run:

```sh
make sim configs/duo.toml BENCH=local/bench.toml
```

Expect `PASS system_tb case=code_visibility`. The application rewrites a function in RAM and prints `VISIBILITY PASS` over the UART after FENCE and FENCE.I publish each new version.

A case that tests a device names a [bench role](manifests.md#bench), such as `uart` or `gpio_a`, in `when.devices`.
Prism binds each role to one installed device and passes the case that device's base address, interrupt bit and EXEMPT bit, so the case runs wherever your memory map places the device.
Application cases use the boot service's UART. The GPIO and SPI loopbacks
follow the logical port names in your SoC manifest.

In a bench application, include `prism_memory_map.h` and `soc_bench_bindings.h`.
For example, `BENCH_GPIO_A_REGS` points to the GPIO bank that the bench drives,
even if you name the device `panel`. With its interrupt connected,
`BENCH_IRQ_GPIO_A_HANDLER` names the callback and `BENCH_IRQ_GPIO_A_MASK`
selects the same source in the interrupt controller.

## Write a test program

`PROGRAM` and program cases link a program at the RAM base in your memory map and start every hart there.

- C runs on `system_tb`. Hart 0 calls `benchmark_main()`. On a multi-hart SoC, each other hart calls `benchmark_hart(unsigned hart)`, which returns at once unless you define it. After the return, the startup code clears `mie` and executes WFI.
- Assembly runs on the core and tile benches. Start at `_start` and end with:

```asm
csrwi mie, 0 # Mask interrupts so that the WFI ends the simulation.
wfi
```

Prism passes `+FINISH_ON_WFI`, so a WFI with `mie = 0` ends the simulation, cleans the caches and reads final RAM after every hart reports `halted` and `flushed`.
A store can retire while its line is dirty in a cache, so the retirement-record check and the final-RAM check establish different effects.
Install a trap handler in RAM and set `mtvec` before taking a trap; trap entries count toward `MAX_INSTRUCTIONS`.

When several harts race to store whole words, each checked word must hold one complete result.
Byte and halfword stores can replace individual parts of a word.
Give every other checked word one deterministic final value.
The C startup reserves a private 4 KiB stack for each hart in the unchecked range.
Mark values that legitimately differ from Spike, such as a cycle count, as `.unchecked`. In C, declare the variable at file scope without an initializer:

```c
#include <stdint.h>
#include "unchecked.h"

volatile uint32_t cycle_sample PRISM_UNCHECKED;
```

In assembly, reserve the storage in a section with no image bytes:

```asm
.section .unchecked,"aw",@nobits
.balign 4
cycle_sample:
    .zero 4
```

The storage starts at zero and stays out of the final-RAM comparison.
An assembly file in `verification/programs/single_core/` or `verification/programs/hart_tile/` joins the shared `assembly_*` cases through their `sources` patterns in [`verification/program_cases.toml`](../verification/program_cases.toml).
Set `reference = false` on a program input only when its environment prevents a Spike comparison, and give the reason in a comment.

## How the Spike comparison works

Prism runs Spike as a library through its reference adapter, `verification/spike_reference.cpp`, and pairs RTL and Spike events with its comparator, `verification/stream_compare.py`.
The adapter models machine-mode RV32 harts, 16- and 32-bit instructions and flat RAM.
On one hart, the comparator checks each retirement and trap entry in order, then the final halt record, then final RAM outside `.unchecked`.
The adapter checks each RTL record's PC and encoding before it uses any of the record's values:

- For an interrupt record, the adapter raises that pending bit for one Spike step, and the comparator checks the resulting trap.
- For reads of `mip` and the supported cycle, time and performance counters, the adapter takes the value from the RTL record. Spike still computes `instret` and `minstret`, including their high halves.
- For loads outside RAM, the adapter takes the bytes from the RTL memory effect.
- For stores outside RAM, the comparator checks the address, mask and data. Device state is not modeled, so check device behavior with a directed bench.

On several harts, each record carries a hart number and the records arrive in RTL retirement order. The adapter constructs each Spike hart with its slot's ISA and steps the hart that each record names, so harts interleave as they retired in the RTL; `stream.json` adds `matched_records_per_hart` and `matched_instructions_per_hart`.
A store can become visible to another hart before or after it retires, so Spike takes each shared-RAM load value and SC result from the RTL record. The memory model, `verification/memory_model.py`, checks those values against [RVWMO](https://docs.riscv.org/reference/isa/v20260120/unpriv/rvwmo.html):

- A load returns a value from the program image or from some store, and never a value that the loading hart knows was overwritten. A hart knows its own stores and the stores it read at that byte. After a FENCE or `.aq` that orders its earlier loads before later ones, it also knows each store that the stores it read were ordered after by the writer's FENCE or `.rl`.
- A store that retires within 32 records per hart after a load can be the load's source, because a cache can accept a store before the stage that reports its retirement.
- An [aligned load](https://docs.riscv.org/reference/isa/v20260120/unpriv/rv32.html#ldst) must see a value that whole stores can produce. Two competing word stores cannot supply half the word each.
- An AMO writes immediately after the store it reads. A successful SC needs this hart's LR reservation. The same hart can write the reserved bytes between LR and SC. A write by another hart breaks the reservation.
- A software interrupt entry needs another hart's store to the interrupt controller's `msip_set` before it or within the slack after it, because that store retires after its write completes.
- In final RAM outside `.unchecked`, a byte whose stores the records order completely must match Spike. Where stores race, each byte must come from a possible last store. The bytes together must be possible in one order of whole writes.

The memory model rejects only what these rules prove; an outcome that only address, data or control dependencies forbid passes.
The litmus and atomics programs also end the comparison with EBREAK when their own report is not `MH_OK`.
A boot-service application, such as `coherent_parallel`, boots Spike from the boot service ROM: every hart starts at the ROM base and takes the same restart jump that the SoC serves to its first fetch, and a store to ROM faults.
On several harts where any tile publishes no retirement records, `system_tb` compares final RAM with Spike's image, word by word outside `.unchecked`, and boot-service applications run without Spike.
The shared program cases of `datapath_tb` and `core_tile_tb` come from `verification/program_cases.toml`; [core tiles](test-catalog.md#core-tiles) lists them.
An entry with `sources` or `stress_seeds` expands into one case per program, named `<case>/<source stem>` or `<case>/seed<NN>`.
Program cases with the same bench and parameter values share one compiled model, which Prism rebuilds when a source, tool or option changes.
