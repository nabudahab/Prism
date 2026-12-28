# Build system

Look up how Prism turns your [manifests](glossary.md) into simulations,
netlists and bitstreams, which file decides each part of a build, and where to change the build itself.

## How a build works

Every action is one `make` command that names a verb and a manifest:

1. `make` passes the verb, manifest and variables to `scripts/workflow.py`. It
   rejects a verb that does not take that kind of manifest and any variable the
   verb does not accept.
2. Prism reads the manifest, every file it `extends`, the tile, each component
   and its dependencies, and the memory map. It checks that the parts connect,
   then writes generated inputs into the SoC's build directory: ISA and
   microarchitecture package settings, the peripheral assembly, memory-map RTL,
   C headers, the linker script and the software target.
3. The verb runs its tools on those inputs. `lint` and `sim` use Verilator by
   default, and `sim` compares programs with Spike. The RISC-V GCC that
   `CROSS_COMPILE` selects builds test programs and the
   [boot service](glossary.md); `make sdk` prepares an application, which
   builds with the same compiler through PlatformIO. Vivado runs `synth`,
   `route`, `gls`, `bitstream` and `program`.

An FPGA build runs in stages. `synth` produces a netlist, the design as connected
FPGA primitives. `route` places and routes it, `bitstream` also writes the FPGA
image, and `program` loads that image. [FPGA build stages](#fpga-build-stages)
describes what each stage reuses.

## Manifests

A manifest is a TOML file that states one layer's decisions. Every manifest path
resolves relative to the file containing it, and a SoC, system, component or
platform manifest can inherit from another with `extends`.
[Manifest keys](manifests.md) lists every key.

| Manifest | Supplied file | What it decides |
| --- | --- | --- |
| SoC | `configs/duo.toml`, your SoC manifest; `configs/base.toml` for one-tile commands | Tiles with their cores, ISAs, caches and settings, fabric, memory map, storage and bus components, peripherals, boot service and `target_clock_mhz` |
| System | `configs/system.toml`, your system manifest | SoC instances, clocks, routes between SoCs, UART bridges and board pins |
| Tile | `source/core_tiles/<core>/tile.toml` | The core and caches that a component's benches run with |
| Memory map | `source/soc/memory.toml` | Addresses, sizes, interrupt sources, DMA request numbers and watchdog EXEMPT bits |
| Component | `core.toml`, `fabric.toml` or `component.toml` at the component's root, and storage and bus manifests such as `source/soc/memory/bram.toml` | Sources, entry points, interfaces, configurable values, capabilities and benches |
| Platform | `source/platform/<board>/platform.toml` | FPGA part and its architecture, clock generator, pin resources and constraint files |
| Architecture | `source/memory_primitives/architectures/<name>/architecture.toml` | The source file that builds each [memory primitive](memory.md#use-a-memory-in-your-rtl) on one FPGA architecture |
| Boot service and runtime | `boot/service.toml`, `boot/runtime.toml` | Boot service program and application runtime |
| Bench description and case table | Beside the bench | A bench's top, parameters and [cases](verification.md#change-a-case) |

Each decision belongs to one of these files. Your SoC manifest chooses
each tile's ISA, core settings and cache settings. A core's `core.toml` lists the
values it accepts and their defaults, and its packages implement
them. A cache's `component.toml` does the same for its geometry, store-queue capacity
and coherence protocol, and its RTL package derives its types from them. Variables choose workloads, limits, tools, effort and host
devices, never hardware.

## Command format

Run from the repository root:

```sh
make lint configs/duo.toml
```

Use `make <verb> [<manifest>] [VARIABLE=value]`. Supply the manifest for each
verb that takes one. `make` alone prints help, and `make clean` takes no manifest.
Use paths without whitespace for the repository, `PRISM_VERIFY_ROOT` and the manifest.
Variable names and values are case-sensitive.
Keep each assignment in one argument, with no spaces around `=`. For example,
`make route configs/system.toml EFFORT=max` runs the `max` strategies.
`make help` lists the variables each verb accepts.

## Verbs

| Verb | Manifest | Required variables | Result |
| --- | --- | --- | --- |
| `check` | [SoC](glossary.md) or system | — | Validate and prepare build inputs |
| `lint` | SoC or system | — | Elaborate connected RTL with Verilator |
| `sim` | Component, SoC or system | — | Run a suite, bench, case, program or boot-service application |
| `prove` | Component with proof checks | — | [Prove instructions](verification.md#prove-a-cores-instructions) or [cache snoop responses](verification.md#prove-data-cache-snoop-responses) within a cycle bound |
| `benchmark` | SoC | — | Measure C workloads on on-chip RAM |
| `synth` | SoC or system | `PLATFORM` for a SoC | Netlist, utilization and timing estimate |
| `route` | SoC or system | `PLATFORM` for a SoC | Place, route and report timing |
| `gls` | SoC | `PLATFORM` | Compare the suite, a bench, case or program with gate-level netlists |
| `bitstream` | System | — | Build a timing-checked FPGA image and `bitstream.json` |
| `program` | System | — | Program the matching image through JTAG |
| `upload` | SoC or system | `PORT` plus either `APP` or `RESTART=1` | Upload or restart an application |
| `sdk` | SoC or system | `OUTPUT_DIR` | Create or refresh a firmware application; a system also supplies its clock rates |
| `editor-sv` | SoC | — | Generate headers and [slang-server settings](development.md#1-prepare-systemverilog-editing) |
| `help` | None | — | Show command help |
| `clean` | None | — | Remove generated framework output |

Where the required-variables column shows a dash, the verb and manifest suffice.
For example, `make route configs/system.toml` builds the board top at the clocks
in your system manifest with `GOAL=fmax`, `EFFORT=high` and `THREADS=4`.
SoC-level `synth`, `route` and `gls` take `PLATFORM=nexys_video`, the directory
under `source/platform/` that supplies the FPGA part. A system manifest's `[board]`
table selects its platform, so system builds reject `PLATFORM`.

One-tile rule: `BOUNDARY=core` and `BOUNDARY=tile` need one tile on a fabric
whose manifest omits `integration.tile_array`, such as `direct` in
`configs/base.toml`. A SoC on a tile-array fabric such as `atomic_snoop` is a
[tile array](glossary.md) even with one tile, so `BOUNDARY=core` and
`BOUNDARY=tile` reject `configs/duo.toml`. Tile arrays support `check`, `lint`,
`sim`, `benchmark` (with on-chip RAM), `synth` and `route` at `BOUNDARY=cpu` or
`soc`, and `gls` at `BOUNDARY=soc` or on `system_tb` RAM cases.

`check` checks whether the parts in your configuration can be connected. For
example, it rejects a core and fabric with different bus interfaces, a peripheral
outside its region, a core that cannot run the selected boot service, or a system
route with the wrong width or clock domain. It
checks source paths and prepares the generated RTL and software headers used by
builds. Expect `PASS check:` and the generated-input directory. Build actions
perform these checks automatically; `check` stops after this preparation. Use
`lint` to elaborate RTL, `sim` to exercise behavior, and the FPGA actions for
synthesis and timing checks.

`RESTART=1` restarts retained applications behind a UART bridge. A system with
several independent upload destinations also needs `INSTANCE`.
Verilator evaluates the core's ISA constants during preparation, and preparing a
system builds each SoC's boot service with the RISC-V toolchain.

## Simulation modes

Without `BENCH`, `CASE`, `COVERS`, `PROGRAM`, `IMAGE` or `APP`, `sim` runs the manifest's
[suite](#what-the-suite-runs). The variables select a smaller run:

| To run | Command variables | What runs |
| --- | --- | --- |
| One bench | `BENCH` | Every applicable case, or the default run for a bench without a case table |
| One case | `CASE`, optionally with `BENCH` | The named case, including expanded names such as `assembly_lat7/test_alu_fwd` |
| One part of a SoC | `COVERS` | The part's benches, C examples and runners, then every applicable SoC case whose `covers` lists the tag |
| One program source | `PROGRAM`, optionally with `BENCH` | RAM-linked C on `system_tb`, or RAM-linked assembly on the tile's program bench, compared with Spike by default |
| One prepared image | `IMAGE` and `BENCH` | The image on a program bench |
| One application ELF | `APP`, optionally with `EXPECT` or `TIMEOUT_MS` | The SoC's boot service runs the ELF at `target_clock_mhz` |

`CASE` searches the manifest's suite. When more than one bench has a case with
that name, supply `BENCH` to choose one. A [bench description](manifests.md#bench)
can also select a single case with its `case` key.

Use `SIMULATOR=xsim` or `SIMULATOR=questa` with `BENCH` or `CASE` to select
a SystemVerilog run. Suites and cases that compare against Spike use Verilator.

`COVERS` takes a [`covers` tag](manifests.md#bench), uses your SoC manifest and
replaces the other selectors. It runs the part's benches, C examples and runners
as the SoC suite does, in the same output directory and with the same models, and
leaves out the coverage inventory:

| Tag | Part |
| --- | --- |
| `tile` | Each distinct tile, with its core and caches |
| `fabric` | The fabric |
| `coherent` | The fabric, when it has a coherent interface |
| `fabric_masters` | The fabric, when your SoC installs a bus master such as DMA |
| A `[components]` slot, such as `ram` | That slot's component |
| A bench role, such as `uart` | The component of the device bound to that role |

An unknown tag, or a tag whose part your SoC does not install, stops the command
and lists the tags of the parts your SoC installs. A tag that selects no bench,
example, runner or applicable case also stops the command. `COVERS` selects a case by its
`covers` tags. `covers_interfaces` counts in the coverage inventory but does not
select the case.

`PROGRAM`, `IMAGE` and `APP` use your SoC manifest. Use `BENCH=datapath_tb`
to run assembly on the datapath bench. Native program benches start at the
RAM base in your SoC memory map. They accept `.S`, `.s` and `.asm` files and
use a memory latency of two cycles by default. Set `memory_latency` in a
bench description or case to change the latency for that run.
A RAM-linked C program uses `system_tb`'s `RAM_LAT` parameter, which defaults
to one cycle. An explicit bench description with `CASE = '"coherent_program"'`
in its `[parameters]` runs C through the coherent application fixture.
Prism compares every retirement record with Spike; on a SoC with several harts,
Spike steps the harts in RTL retirement order and Prism checks shared-memory
values against store visibility, or compares final RAM only when a tile
publishes no retirement records ([Compare several harts with Spike](verification.md#compare-several-harts-with-spike)).
[Run one bench or case](verification.md#4-run-one-bench-or-case) shows a
`BENCH` and `CASE` run.

### What the suite runs

| Manifest | What `make sim <manifest>` runs |
| --- | --- |
| Component | Its `unit_tests` benches, its C `examples`, then its `[[test_runners]]` |
| Core or cache | The same. [Benches with their own entry point](manifests.md#shared-component-keys) run on their own, and the others run in the tile that its `test_tile` key names |
| SoC | Each distinct tile's benches, then the benches that its cores and caches run on their own, then the installed components' benches, C examples and runners, dependencies first, then the SoC cases whose conditions match, then a coverage inventory |
| System | The UART bridge's suite and a module inventory, then the applicable `prism_system_tb` cases. Run each SoC's suite with its SoC manifest |
| Platform or architecture | Its C `examples`, then its `[[test_runners]]` |

The suite ends with `Summary: N skipped, M coverage warnings`, each `SKIP` line,
then `PASS sim` and the manifest's path. Inventory warnings are advisory. A
missing optional tool, such as Vivado or the Spike libraries, produces a `SKIP`
line for each affected runner or case; a missing required tool stops the suite
([runner prerequisites](manifests.md#shared-component-keys)).

## FPGA build stages

`synth`, `route`, `bitstream`, `program` and `upload` are separate steps.
This section and the next describe `TOOLCHAIN=vivado`; with
another [toolchain](#fpga-toolchains), its place-and-route tool takes Vivado's
part in each attempt.
`route`, `gls` and `bitstream` synthesize first and reuse the netlist of an
earlier run whose inputs, `GOAL` and, for a SoC, `THREADS` are unchanged.
The inputs include every compilation unit selected by the entry point.
A reused netlist prints `Reusing synthesis`. `route` and `bitstream` then reuse
the place-and-route attempt of each strategy from an earlier run at any `EFFORT`
when its inputs are unchanged and its Vivado run ended in a timing pass or a
timing miss. The inputs are the netlist and the synthesis inputs behind it,
including constraints, the implementation scripts, the strategy, Vivado and,
for a system, `THREADS`. The output says `Reusing strategy <name>`. An attempt
whose Vivado run failed or stopped for any other reason runs again. A system
`bitstream` after a `route` that met timing at the same `EFFORT` writes the image
from that routed design without routing again. If export fails, `bitstream`
tries the next strategy of the level. If it still needs an image after those
attempts, it retries strategies with a saved export failure and a pruned checkpoint.

`bitstream` writes `bitstream.json` in its output directory. `program` and system
`upload` read that file for the same manifest and rehash every recorded input, so
they reject a missing, stale or foreign build. The recorded inputs are the sources,
manifests and generated files that the build read, including original SoC and tile
sources named only by an entry point. An edit to Prism's Python leaves the
bitstream current until it changes one of those files. `bitstream.json` also records the
toolchain, its version and the files that identify it, and the reports beside the image. A system
`route` or `bitstream`, or a `synth` that rebuilds the netlist, deletes `bitstream.json`.

## FPGA toolchains

`TOOLCHAIN` chooses the tools that build an FPGA target. The selected
[platform manifest](manifests.md#platforms) sets the default (`vivado` when
omitted, `quartus` on `axc3000`).

| `TOOLCHAIN` | Synthesis | Place, route and image | Verbs |
| --- | --- | --- | --- |
| `vivado` | Vivado | Vivado | Every FPGA verb |
| `quartus` | Quartus Prime Pro (`quartus_sh`) | Quartus Prime Pro (`quartus_fit`, `quartus_sta`, `quartus_asm`) | System `synth`, `route`, `bitstream` (`.sof`); SoC `synth`, `route`, `gls` |
| `vivado-placebo` | Vivado, written as EDIF with its constraints | `placebo bitstream` | System `synth`, `route`, `bitstream` |
| `placebo` | `placebo synth` | `placebo bitstream` | System `synth`, `route`, `bitstream`; SoC `synth` |
| `openxc7` | Yosys with the yosys-slang frontend | nextpnr-xilinx, fasm2frames and xc7frames2bit | System `synth`, `route`, `bitstream` |

Placebo builds use the device data that `PLACEBO_GRAPH` and `PLACEBO_DB_ROOT`
name ([environment](#environment)), and `THREADS` sets its worker count.
`placebo bitstream` synthesizes, places, routes and writes the image in each
attempt. With `TOOLCHAIN=placebo`, a system `synth` writes a netlist and
`utilization.json` for inspection, and `route` and `bitstream` do not read them. Prism reads each attempt's routed timing and treats
negative setup or hold slack as a timing miss, as it does for Vivado; an
attempt whose report holds no routed timing is a tool failure.

`TOOLCHAIN=placebo` reads the board's constraint files as they are. Vivado's
synthesis scripts add timing exceptions for the clock-domain crossings between
board clocks, including the crossings of `tile_clocks` and `device_clocks`; Placebo
times those paths as ordinary paths. When a system with
more than one board clock misses timing, the message lists the worst paths and
suggests `TOOLCHAIN=vivado-placebo`, whose netlist carries the exceptions.

Both Placebo toolchains check the board before any tool runs and stop when:

- a selected board resource uses a platform adapter, such as an ADC bound
  through `board.adc`;
- `board.memory` binds an external RAM controller, such as LiteDRAM;
- the platform's `[configuration_properties]` hold anything other than
  `CFGBVS = "VCCO"` and `CONFIG_VOLTAGE = "3.3"`;
- a constraint line uses a command or option outside the subset below, or a
  physical port lacks `PACKAGE_PIN` or `IOSTANDARD`.

| Constraint | Accepted form |
| --- | --- |
| `set_property` | `PACKAGE_PIN`; `IOSTANDARD` `LVCMOS12`, `LVCMOS15`, `LVCMOS18`, `LVCMOS25` or `LVCMOS33`; `CFGBVS VCCO`; `CONFIG_VOLTAGE 3.3` |
| Clocks | One `create_clock`, `create_generated_clock`, `set_clock_uncertainty` on `[get_clocks *]` |
| Paths | `set_input_delay`, `set_multicycle_path`, `set_max_delay -datapath_only -from`, `set_false_path` without `-through` |
| Tcl | `set` variables and `current_instance -quiet` |

`TOOLCHAIN=openxc7` builds 7-series parts without Vivado. A system `synth` runs
Yosys's `synth_xilinx` on the board top and writes `post_synth.json` and
`utilization.json` in `board/openxc7/`. The yosys-slang plugin reads the SoC
sources and Yosys's own Verilog frontend reads the board top, which holds the
clock manager. Each `route` and `bitstream` attempt places and routes that
netlist with nextpnr-xilinx, then converts its FASM output to `routed.bit` with
the Project X-Ray tools fasm2frames and xc7frames2bit. Prism uses the command
lines of the [openXC7 distribution](https://github.com/openXC7/distribution),
whose nextpnr-xilinx finds the chip database for the part; `OPENXC7_CHIPDB`
names another database. `OPENXC7_DB_ROOT` names the prjxray-db directory; Prism
takes the family directory (`artix7`, `kintex7`, `spartan7` or `zynq7`) from
the part number. `THREADS` sets the nextpnr-xilinx thread count, and each
strategy of a higher `EFFORT` tries another placer seed.

The yosys-slang plugin in the OSS CAD Suite release that CI pins as
`OSS_CAD_SUITE` in [its workflow](../.github/workflows/verification.yml) cannot
read Prism's SoC RTL: it rejects the `tri0` and `tri1` SoC input nets and cannot
evaluate the boot ROM's initial image. With that release, the `synth` of a system
that passes the board checks below, such as `verification/configs/system_urbana.toml`,
stops in `read_slang`.

Prism gives nextpnr-xilinx the board's pad assignments and reference clock,
and a clock constraint for each domain that the clock generator supplies.
nextpnr-xilinx names each clock after its net, such as `domain_cpu_clk`. From
the achieved frequency of each clock in nextpnr-xilinx's report, Prism computes
the setup slack of paths within that clock, less the platform's
`uncertainty_ns`, and accepts an attempt whose worst slack is not negative.
These builds check no hold timing and no paths between different clocks.
`bitstream.json` records `"timing_check": "setup-estimate"` for these builds,
and the build prints `Timing check: setup-estimate`. Vivado builds and Placebo
builds record `"setup-hold"`.

`TOOLCHAIN=openxc7` checks the board before any tool runs and stops when:

- the platform part is not a 7-series part;
- a selected board resource uses a platform adapter, or `board.memory` binds an
  external RAM controller;
- the platform's `[configuration_properties]` hold anything other than `CFGBVS`
  and `CONFIG_VOLTAGE`;
- a constraint line is anything other than `PACKAGE_PIN`, an `IOSTANDARD` from
  `LVCMOS12` to `LVCMOS33`, `CFGBVS` or `CONFIG_VOLTAGE` with `set_property`; one
  `create_clock` on the reference clock port; `set_false_path` without
  `-through`; or `set_clock_uncertainty` on `[get_clocks *]`. The return timing
  of `[board.spi]` uses other commands, so a system with SPI inputs on board
  pins builds with Vivado;
- a physical port lacks `PACKAGE_PIN` or `IOSTANDARD`.

`TOOLCHAIN=quartus` synthesizes, places, routes and exports gate-level netlists
for a SoC hierarchy targeting an Altera FPGA whose platform manifest declares
`family` and `toolchain = "quartus"` (such as `PLATFORM=axc3000`). It runs
Quartus Prime Pro with virtual pins on non-clock top-level ports,
`VERILOG_CU_MODE MFCU` and `SYNTHESIS=1`, writing `prism_synth.syn.rpt` into
`synth/<boundary>/quartus/` and `prism_synth.fit.rpt`, `timing.json` and
`summary.txt` into `route/<boundary>/quartus/implementation/`. `GOAL=fmax`
selects `HIGH PERFORMANCE EFFORT` and `GOAL=area` selects `AGGRESSIVE AREA`,
while `EFFORT` tries the Fitter strategies in `scripts/quartus/strategies.toml`.
`gls` with `TOOLCHAIN=quartus` exports functional post-synthesis
(`NETLIST=functional`) or post-route (`NETLIST=routed`, default) Verilog
netlists via `quartus_eda` and compares them against RTL in Questa;
`NETLIST=timing` is unavailable with `TOOLCHAIN=quartus`. `PROGRAMMER=quartus`
loads a `.sof` image with `quartus_pgm`.

## Hardware boundaries

`BOUNDARY` chooses how much of a SoC a verb builds or compares. For `synth`
and `route`, the default is `soc`. With a system manifest, `synth`
and `route` take their top from `[board]`. Omit `BOUNDARY` for those builds.

| `BOUNDARY` | `synth`, `route` | `gls` |
| --- | --- | --- |
| `core` | Native core | Core gate-level bench |
| `tile` | [Tile](glossary.md) | Tile gate-level bench |
| `cpu` | Tiles and [fabric](glossary.md) | — |
| `soc` | Complete SoC | SoC gate-level bench |

At `BOUNDARY=core`, Minor's memory ports take one answer at a time, so `synth`,
`route` and `gls` leave out its logic for
[deferred misses and the access behind the port](interfaces.md#core-and-cache-channels).
Use `BOUNDARY=tile` with caches that defer misses, such as the
[nonblocking data cache](memory.md#nonblocking-data-cache), to include it.

On a tile array such as `configs/duo.toml`, `synth` and `route` accept `cpu` and
`soc`. `gls` accepts `soc` and skips the scalar-only `core` and `tile` views in
suite runs; the [one-tile rule](#verbs) covers `BOUNDARY=core` and
`BOUNDARY=tile`. An explicit `gls` selection (`BOUNDARY`, `BENCH`, `CASE` or
`PROGRAM`) that skips every requested case fails.

`gls` uses the simulation suite's cases. Each supported program bench
selects its hardware boundary. Use `NETLIST=routed` to run a suite that
includes a core bench with same-cycle responses. With Vivado, the default
`NETLIST=timing` requires the entire same-cycle path inside the netlist;
`TOOLCHAIN=quartus` defaults to `NETLIST=routed` and supports Agilex families.
Use `BOUNDARY` on its own to run that boundary's supplied workload, or pair
it with `PROGRAM` to run a specific workload at that boundary.
Use [verification](verification.md) for tests and gate-level simulation, and
[FPGA](fpga.md) for board builds.

## Synthesis goal and effort

`GOAL` chooses what synthesis optimizes. `fmax`, the default, passes no
`synth_design` directive and constrains the target clock. `area` passes
`-directive AreaOptimized_high`. Compare routed utilization and slack to see the
effect on your design.

`EFFORT` chooses how many place-and-route strategies Prism may try to meet the
target clock. Each level tries its strategies from left to right. The first
strategy whose Vivado run succeeds with nonnegative setup and hold slack wins; for
`bitstream`, Vivado must also write its image. A failed Vivado run or image
moves on to the next strategy. If none wins, Prism keeps the best attempt whose
run ended in a timing result, preferring nonnegative hold slack, then the
largest setup slack; it never keeps an attempt whose Vivado run failed.

| `EFFORT` | Strategies tried | Use it to |
| --- | --- | --- |
| `low` | `quick` | Check that a design builds |
| `medium` | `default` | Stop after one full attempt |
| `high` (default) | `default`, `explore` | Build normally and close a small timing miss |
| `max` | `default`, `explore`, `extratiming`, `netdelay` | Close a design at its limit |

Each strategy passes these `place_design` and `route_design` directives; the
[AMD implementation strategies](https://docs.amd.com/r/2025.2-English/ug904-vivado-implementation/Implementation-Categories-Strategy-Descriptions-and-Directive-Mapping)
describe them:

| Strategy | `place_design` | `route_design` |
| --- | --- | --- |
| `quick` | `RuntimeOptimized` | `RuntimeOptimized` |
| `default` | None | None |
| `explore` | `Explore` | `AggressiveExplore` |
| `extratiming` | `ExtraTimingOpt` | `Explore` |
| `netdelay` | `ExtraNetDelay_high` | `Explore` |

`low` tries only `quick`. The other levels start with `default`, so a design
that meets timing on that first attempt finishes after one strategy at any of
those levels; for `bitstream`, Vivado must also write that attempt's image. Each
attempt prints `Strategy <name>: meets timing`, `Strategy <name>: misses timing`
or `Strategy <name>: meets timing, but its export failed`, or says how its
Vivado run failed. When at least one attempt's run ends in a timing result, the
routed summary names the strategy it kept, and `effort.json` in the
implementation directory lists every attempt, its status and its slack.

A SoC `route` judges register-to-register paths, because its boundary I/O delays
are placeholders, and reports timing without failing. `gls` and a system's
`route` and `bitstream` judge every constrained path; `gls` with
`NETLIST=timing`, `route` on a system and `bitstream` fail when the kept attempt
misses timing. When every attempt's Vivado run fails, each of these builds
reports a Vivado failure naming each attempt's `run.log` instead, and writes no
`effort.json`. A system timing failure also names the attempts whose
Vivado run failed. A `bitstream` that could not write the image of any design
that met timing stops with
`bitstream: Vivado could not write the bitstream of any routed design that meets timing`
and names each attempt's `bitstream.log`. These messages name logs in the
attempt's directory, `implementation/attempts/<strategy>/`; `effort.json` and
the kept attempt's reports are in `implementation/`.
[Where to edit the build](#where-to-edit-the-build) shows where each strategy is
defined.

Placebo toolchains read `scripts/placebo/strategies.toml`. It offers `GOAL=fmax`
only and rejects `GOAL=area`. Each strategy adds `placebo bitstream` options:

| `EFFORT` | Strategies tried | Options |
| --- | --- | --- |
| `low`, `medium` | `default` | None |
| `high` | `default`, `depth5` | `depth5`: `--lut-depth-target 5` |
| `max` | `default`, `depth5`, `retime`, `retime_depth5` | `retime`: `--retime-dsp on`; `retime_depth5`: both |

Placebo applies these options during its own synthesis, so
`TOOLCHAIN=vivado-placebo` tries `default` only at every `EFFORT`.

Quartus reads `scripts/quartus/strategies.toml`. `GOAL=fmax` selects
`HIGH PERFORMANCE EFFORT` and `GOAL=area` selects `AGGRESSIVE AREA`. Each
strategy adds Fitter QSF assignments:

| `EFFORT` | Strategies tried | QSF assignments |
| --- | --- | --- |
| `low`, `medium` | `default` | None |
| `high` | `default`, `high_effort` | `high_effort`: `PLACEMENT_EFFORT_MULTIPLIER 4.0`, `ROUTER_TIMING_OPTIMIZATION_LEVEL MAXIMUM` |
| `max` | `default`, `high_effort`, `seed2`, `seed3` | `seed2`/`seed3`: `high_effort` with `SEED 2` / `SEED 3` |

## Variables

| Variable | Applies to | Meaning |
| --- | --- | --- |
| `BENCH` | `sim`, `gls`, SoC `lint` | Bench name, SV file or bench TOML. SoC lint defaults to its synthesis top |
| `CASE` | `sim`, `gls`, `prove` | One applicable case by name, or one check of `prove` |
| `COVERS` | SoC `sim` | [Tag](#simulation-modes) of one part to check. Use it without another selector |
| `PROGRAM` | `sim`, `benchmark`, `gls` | Workload source |
| `IMAGE` | `sim` | Prepared image instead of source |
| `APP` | `sim`, `upload` | Built application ELF. Upload also accepts a binary |
| `BOUNDARY` | `synth`, `route`, `gls` | [Hardware boundary](#hardware-boundaries) |
| `PLATFORM` | SoC `synth`, `route`, `gls` | Directory under `source/platform/` that supplies the FPGA part and default toolchain, such as `nexys_video` or `axc3000`. Required |
| `NETLIST` | `gls` | `functional`, `routed` or `timing` (default `timing` with Vivado; default `routed` with Quartus) |
| `CYCLES` | `gls` | Fixed comparison window. Default uses the RTL reference halt cycle |
| `MAX_CYCLES` | SoC bench runs, `benchmark`, `gls` | Failure limit in CPU cycles. Default 5,000,000, or 2,000,000 with GLS `BOUNDARY`. Case tables can set their own limit |
| `MAX_INSTRUCTIONS` | `sim` Spike comparisons, `benchmark` | Reference record limit across all harts. Default 5,000,000 for `PROGRAM` runs and benchmarks, or the case's limit |
| `EXPECT` | `sim APP=...` | UART text that completes the test. Omit it to finish on WFI with interrupts masked |
| `TIMEOUT_MS` | `sim APP=...` | Simulated timeout. Default 100 ms |
| `PROFILE` | `benchmark`, `sim APP=...` | Set `1` to [profile each hart with a probe](verification.md#profile-stalls-and-compare-runs) |
| `PROFILE_TRACE` | `benchmark`, `sim APP=...` | Maximum cycle-trace rows per hart. Requires `PROFILE=1` |
| `CACHE_OPT` | `benchmark`, `sim APP=...` | Set `1` with `PROFILE=1` for [cache analysis](verification.md#compare-cache-misses-with-belady-opt) |
| `SIMULATOR`, `GUI` | Selected SystemVerilog runs without Spike | `verilator` (default), `xsim` or `questa`. Set `GUI=1` with `SIMULATOR=xsim` or `SIMULATOR=questa` to open the waveform viewer |
| `TOOLCHAIN` | `check`, `synth`, `route`, `gls`, `bitstream` | [FPGA toolchain](#fpga-toolchains): `vivado`, `quartus`, `placebo`, `vivado-placebo` or `openxc7`. Defaults to the platform's `toolchain` (`vivado` when omitted). `check` applies it to a system manifest |
| `THREADS` | `synth`, `route`, `gls`, `bitstream` | Vivado, Quartus, Placebo or nextpnr-xilinx threads, 1–8, default 4 |
| `JOBS` | `sim`, `benchmark`, `prove` | Parallel C++ compile jobs for each Verilator model, or parallel checks of `prove`. Default is the number of CPUs the command may use. A model built with another value is reused |
| `GOAL` | `synth`, `route`, `gls`, `bitstream` | [Synthesis goal](#synthesis-goal-and-effort): `fmax` (default) or `area` |
| `EFFORT` | `route`, `gls`, `bitstream` | [Place-and-route effort](#synthesis-goal-and-effort): `low`, `medium`, `high` (default) or `max` |
| `INSTANCE` | System `upload`, `sdk` | SoC instance; `upload` also takes a UART bridge. Required when the system has several |
| `PORT` | `upload` | Serial device; required |
| `MONITOR`, `RESTART` | `upload` | Both default to `0`. Set `MONITOR=1` to read UART output or `RESTART=1` to restart a retained bridge application |
| `PROGRAMMER` | `program` | `vivado`, `quartus` or `openfpgaloader`. Defaults to the platform's `programmer` (`vivado` when omitted) |
| `HW_TARGET`, `HW_SERVER` | `program` | With `PROGRAMMER=vivado`: cable-name filter (default `*`) and hardware server (default `localhost:3121`) |
| `CABLE` | `program` | With `PROGRAMMER=quartus`: which connected cable to use; the programmer chooses when omitted |
| `BITSTREAM` | `program` | Explicit image; bypasses manifest matching |
| `OUTPUT_DIR` | `sdk` | Application directory; required |
| `ARGS` | Directed SoC runs, `benchmark` | Extra script options |
| `OUTPUT` | `check`, `sim`, `prove`, `benchmark`, `synth`, `route`, `gls`, `bitstream`, `program`, `upload` | [Output directory](#output-locations). Repeat on consuming actions |

`PROGRAM` is source, `IMAGE` is prepared test data, and `APP` is a built application.
`lint` and `sim` elaborate a [bench description](manifests.md#bench)'s `top` with its `parameters`.
Keep `CYCLES` for a chosen GLS window and `MAX_CYCLES` for a timeout.
`ARGS` cannot set an option that a manifest, bench description or variable owns.
A directed SoC bench run takes `ARGS=--finish-on-wfi` for [completion](verification.md#write-a-test-program).
`benchmark` takes `--counters`.
Clocks come from manifests. A SoC's `target_clock_mhz` sets the CPU clock for
SoC synthesis, GLS and `sim APP=...`. A system's `[clocks]` supplies board clocks.

## Environment

| Variable | Meaning |
| --- | --- |
| `CROSS_COMPILE` | RISC-V GNU tool prefix. Repository commands and the examples under `examples/` default to `riscv-none-elf-`; Prism's PlatformIO platform uses it when set, and its pinned xPack package otherwise |
| `CXX`, `VERILATOR` | Host C++ compiler that builds Verilator models and the Spike adapter, and Verilator executable |
| `VIVADO`, `XVLOG`, `XELAB`, `XSIM` | Vivado and Xsim executable overrides |
| `QUARTUS_ROOTDIR`, `QUARTUS_SH`, `QUARTUS_PGM` | Quartus Prime Pro install directory and executable overrides; defaults are `quartus_sh` and `quartus_pgm` on `PATH` |
| `QUESTA_BIN`, `VLIB`, `VLOG`, `VSIM` | Questa bin directory and executable overrides; defaults are `vlib`, `vlog` and `vsim` on `PATH` |
| `PLACEBO`, `PLACEBO_YOSYS`, `OPENFPGALOADER` | Placebo, the Yosys that Placebo's Yosys frontend runs, and openFPGALoader executables |
| `PLACEBO_GRAPH`, `PLACEBO_DB_ROOT` | Placebo's compiled device graph, with its `.nodes` index beside it, and its device database directory. Required for Placebo place and route |
| `PLACEBO_FRONTEND` | Placebo's RTL frontend, `yosys` or `slang`. Default lets Placebo choose |
| `YOSYS`, `NEXTPNR_XILINX`, `FASM2FRAMES`, `XC7FRAMES2BIT` | Executables of `TOOLCHAIN=openxc7`; the defaults are `yosys`, `nextpnr-xilinx`, `fasm2frames` and `xc7frames2bit`. Yosys loads the yosys-slang plugin as `slang` |
| `OPENXC7_DB_ROOT`, `OPENXC7_CHIPDB` | The prjxray-db directory that holds one directory per device family, required for OpenXC7 place and route; and, optionally, a nextpnr-xilinx chip database that replaces the one installed for the board's part |
| `SPIKE_ROOT`, `SPIKE_LIB` | Spike headers and libraries |
| `RISCV_FORMAL`, `SBY` | riscv-formal checkout, and the SymbiYosys executable of `make prove`, default `sby` |
| `GENERATE` | `0` keeps a build from running an [upstream generator](manifests.md#generated-sources). Benches that need sources not yet generated print `SKIP`, and other commands stop. Default runs it when a build first needs its output |
| `PIO` | PlatformIO executable for SDK preparation and application Makefiles |
| `PRISM_VERIFY_ROOT` | Test artifact store. Defaults to `build/verification`. After you change it, each output link moves to the new store on its next run unless a session using the old store holds it |
| `PRISM_VERIFY_KEEP_MODELS` | `1` retains model compilation intermediates for debugging generated C++ and compiler output |
| `PRISM_VERIFY_BUDGET_MIB` | Test artifact store size limit; default 2048 |

[Set CROSS_COMPILE](getting-started.md#3-set-cross_compile) shows the toolchain setup.
Without the Spike headers and libraries, `sim` skips reference-backed cases and programs.
When a build resolves a SoC, the `isa` of the `[[tiles]]` block, or the core manifest's
default, sets the compiler `-march`
and the ISA that Prism's Spike adapter uses, and the elaborated core package must
declare it in its native ISA. Verilator must be available when resolving a hardware manifest,
including for SDK preparation. `SPIKE_ROOT` and `SPIKE_LIB` locate the Spike
headers and libraries; without both, Prism treats Spike as missing.

Prism checks the store periodically during verification and again before a
session succeeds. Several short commands can run between checks.
When the store exceeds `PRISM_VERIFY_BUDGET_MIB` or 16,384 files, Prism removes
the least recently used entries that no running session holds. When that is not
enough, the run stops with a message naming the limit it hit. Raise
`PRISM_VERIFY_BUDGET_MIB` for the size limit. For the file limit, run fewer
benches per command or leave `PRISM_VERIFY_KEEP_MODELS` at `0`.

## Output locations

Actions print their output location. A SoC action writes under the SoC's
build directory, `build/objects/<name>-<hash>/<isa>/`, or
`build/objects/<name>-<hash>/tile-array/` for a tile array such as
`configs/duo.toml`. A system action writes to `build/systems/<name>-<hash>`. Each
hash identifies the manifest path, so two manifests with the same name keep
separate output.

`prove` writes to `build/proofs/<core directory>-<hash>/`.

Sources that an [upstream generator](manifests.md#generated-sources) produces go
to `build/upstream/<component name>-<hash>/`, which every build in the checkout
shares. The log beside that directory has the same name and ends in `.log`.

| Verb | SoC output | System output |
| --- | --- | --- |
| `synth` | `synth/<boundary>/` | `generated/synth/board/` |
| `route` | `route/<boundary>/implementation/`, with the netlist in `synth/<boundary>/` | `generated/synth/board/implementation/` |
| `gls` | `gls/<bench>/<case>/` for case results and `gls/<boundary>/` for each netlist | Not used |
| `bitstream` | Not used | `generated/synth/board/implementation/prism_system.bit` (`.sof` under `board/quartus/` for Quartus); `bitstream.json` in the output directory |

With `TOOLCHAIN=placebo`, `vivado-placebo`, `openxc7` or `quartus`, a system build writes its files
under `generated/synth/board/<toolchain>/`, so each toolchain keeps its own netlist
and attempts. For Placebo and OpenXC7, `prism_system.bit` links to the selected
`routed.bit` and uses a copy when hardlinks are unavailable; for Quartus, `quartus_asm` writes
`prism_system.sof`.
A SoC `synth`, `route` or `gls` with a non-Vivado `TOOLCHAIN` writes under a `<toolchain>/` subdirectory.

For a SoC, `synth` and `route` with `OUTPUT` write the netlist directly into
that directory. `route` writes its result under `OUTPUT/implementation/`.
For a system, the netlist goes under `OUTPUT/generated/synth/board/` and
the routed result under `OUTPUT/generated/synth/board/implementation/`.
Strategy reports stay in `implementation/attempts/<strategy>/` for reuse. Prism
keeps the selected strategy's checkpoints and links its files into
`implementation/`, with copies when hardlinks are unavailable.
Builds, simulations, tests, `lint`, `program` and `upload`
record the command, variables, child commands and status in `run.json`. These
runs lock their output directory. A system `check`, or a SoC `check` with
`OUTPUT`, takes the same lock while it writes generated inputs. `program` and system `upload` find the matching
bitstream descriptor through the same manifest.
`OUTPUT` relocates that output; repeat its value when programming or consuming the build.
`sim` and `benchmark` use the test artifact store for simulation results.
Component suites in one checkout share that store and run one at a time.
Their `OUTPUT` may lie under `build/` or under `outputs/`, `cache/` or `tmp/`
inside the configured `PRISM_VERIFY_ROOT`. Use a path under `build/` for GLS.
For a system's `sim`, `OUTPUT` relocates the results and the system's own fixture,
including its copy of each SoC. `sim` also generates each SoC's inputs in that
SoC's build directory, which `OUTPUT` does not relocate. The directed, program and
tile unit models of a SoC bench or case selected through the system manifest stay
there too.
`sim APP=...` compiles its model into `OUTPUT`. Use a path under `build/` or
outside the checkout.
`sdk` writes the whole application to `OUTPUT_DIR`; [firmware](firmware.md) describes
its files. Applications under `local/` or outside the checkout survive repository cleanup.
Applications keep their own build directories and clean rules.
`make clean` removes framework output; copy results you want to keep before cleaning.

Verification keeps reusable simulation executables and removes their compilation
intermediates after a successful build. A later run reuses a model while its
Verilator command, apart from `JOBS`, the host tools, the names of the HDL files
(`.v`, `.sv`, `.vh`, `.svh`) directly in its include and library directories
and every file Verilator read for it are unchanged. Otherwise it rebuilds the
model from scratch. CI checks the same inputs before reusing a compiled model
from an earlier run. CI assigns each core bench and each integration manifest
a stable build path so a change in worker order preserves model reuse. CI can
reuse the compiled Spike adapter object across jobs. Each job links it against
its own Spike libraries. Workers in the job share the executable when its inputs
match. Each simulation and its comparisons run again.

For a nested include such as `` `include "ports/request.svh" ``, adding
`ports/request.svh` to an earlier include directory also triggers a rebuild.
An unrelated file in that subdirectory leaves the model in use.

With [ccache](getting-started.md) installed, a rebuild can reuse compiled C++
files whose source text, flags and compiler match the cached version.
`make benchmark` models are reused while the sources and parameters
that the benchmark runner lists are unchanged. Directed bench cases
and tile unit benches that elaborate alike share one model, kept with its
`compile.log` in a `verify/models/` directory under the SoC's build directory.
Program cases keep their models in the same `verify/models/` directory, each
with a sibling `<model>.compile.log`. A standalone component bench keeps its model in `models/<bench>/` under its
output directory, beside `models/<bench>.compile.log`; case-table standalone
benches share a compiled model under `models/<bench>-<hash>/` whenever their
entry point, memory map and elaboration parameters match. Repeat the same
`OUTPUT` to reuse that model across standalone case runs, each with its own
result directory. Identical compacted `simulate` executables in the
verification store are deduplicated by hardlink under `blobs/`. Set
`PRISM_VERIFY_KEEP_MODELS=1` before building
when debugging generated C++ or compiler output. The artifact store owns model
output directories. A relocated model output must be a fresh path, reused only
with the same store; Prism rejects a directory that the store did not create.

## Where to edit the build

| Change | Edit | Framework tests in `tests/` |
| --- | --- | --- |
| Add a verb or variable, or change what a verb runs | `scripts/workflow.py`: `VERBS`, `VARIABLES` and the verb's handler | `test_workflow.py` |
| Change how a manifest kind is read or checked | `scripts/build/manifests.py`, then `layout.py` (SoC), `components.py` (component), `system.py` (system), `memory.py` (memory map) or `platforms.py` (platform) | `test_manifest_keys.py`, `test_manifest_inheritance.py`, `test_system_manifest.py`, `test_memory_config.py` |
| Change a generated input | The generator in `scripts/build/` for that part: `isa.py`, `microarchitecture.py`, `fabric.py`, `dcache.py`, `tiles.py`, `multitile.py`, `soc.py`, `registers.py`, `memory.py`, `software.py` | `test_isa_config.py`, `test_fabric_config.py`, `test_dcache_config.py`, `test_tiles.py`, `test_multitile.py`, `test_soc_composition.py`, `test_registers.py`, `test_software_target.py` |
| Change which benches `make sim` runs | `scripts/build/component_tests.py`, `bench_cases.py`, `system_tests.py`, `test_inventory.py` | `test_component_tests.py`, `test_system_tests.py`, `test_test_inventory.py` |
| Change what `make prove` checks | `scripts/build/proof.py`, `verification/proof/` | `test_proof.py` |
| Change synthesis or its reports | `scripts/vivado/synthesize.tcl`, `synthesis_reports.tcl` | `test_workflow.py`, `test_tcl_audits.py` |
| Change what `GOAL` or `EFFORT` runs | `scripts/vivado/strategies.toml`, or `strategies.toml` in `scripts/placebo/` or `scripts/openxc7/` | `test_implementation.py`, `test_placebo_backend.py`, `test_openxc7_backend.py` |
| Change how an FPGA build picks its memories | `scripts/build/memory_primitives.py`; the files are in `source/memory_primitives/architectures/` | `test_memory_primitives.py` |
| Change a toolchain or programmer | `scripts/build/toolchains/`: `vivado.py`, `placebo.py`, `openxc7.py`, and `__init__.py` for the list and `program` | `test_placebo_backend.py`, `test_openxc7_backend.py`, `test_system_operations.py` |
| Change how a Placebo or OpenXC7 attempt is run or judged | `scripts/placebo/attempt.py`, `scripts/openxc7/attempt.py` | `test_placebo_backend.py`, `test_openxc7_backend.py` |
| Change synthesis or attempt reuse, or how the kept attempt is chosen | `scripts/build/implementation.py` | `test_implementation.py`, `test_gate_level.py` |
| Change place and route of a SoC | `scripts/vivado/implement_checkpoint.tcl`, `strategy_steps.tcl` | `test_workflow.py` |
| Change board builds | `scripts/build/system_platform.py` and `source/platform/<board>/` | `test_system_platform.py`, `test_system_operations.py`, `test_placebo_backend.py` |
| Change gate-level simulation | `scripts/gate_level.py`, `scripts/vivado/gate_level.tcl` | `test_gate_level.py` |
| Change firmware, SDK or upload | `scripts/firmware.py`, `scripts/sdk.py`, `scripts/build/software.py`, `scripts/uart_upload.py` | `test_sdk.py`, `test_software_target.py`, `test_uart_upload.py` |

Run the framework tests after a change:

```sh
PYTHONPATH=.:verification python3 -m unittest discover -s tests -p 'test_*.py'
```

Expect `OK`; tests whose tools are missing report as skipped.

In `scripts/vivado/strategies.toml`, `[goal.<name>]` lists the `synth_design`
options for that `GOAL`. Each `[strategy.<name>]` lists the Vivado commands of one
attempt: `place` runs before `post_place.dcp` is written and `route` after it.
`[effort]` lists the strategies each `EFFORT` level tries, in order. Keep
`medium`'s strategies at the start of `high` and `high`'s at the start of `max` so
each level can stop at the same passing strategy. `low` has its own short run.
For example, to let `max` also try spreading logic for a congested design, add a
strategy and name it last:

```toml
[strategy.spread]
place = [
    ["opt_design", "-directive", "Explore"],
    ["place_design", "-directive", "AltSpreadLogic_high"],
    ["phys_opt_design", "-directive", "AggressiveExplore"],
]
route = [["route_design", "-directive", "Explore"]]

[effort]
max = ["default", "explore", "extratiming", "netdelay", "spread"]
```

Change the `max` line in place; a second `[effort]` table is a TOML error.
Expect `make route configs/duo.toml EFFORT=max PLATFORM=nexys_video` to try
`spread` only when the four earlier strategies miss timing.

## Use another FPGA toolchain

A system build drives one backend in `scripts/build/toolchains/`; `vivado.py`,
`quartus.py`, `placebo.py` and `openxc7.py` are the supplied ones. Another toolchain adds a backend there
and its name to `NAMES` and `load()` in `__init__.py`. It keeps the same `GOAL`
and `EFFORT` values, so Make commands, manifests and guides stay the same. The
`Toolchain` protocol in `__init__.py` lists what a backend provides:

| Step | Backend member | What it provides |
| --- | --- | --- |
| Board check | `check(design)` | Rejects a board design the tool cannot build, before any tool runs |
| Synthesis | `write()`, `synthesize()` | Scripts or a design file under `board/<toolchain>/`, and a synthesis record whose key changes with every input |
| Place and route | `attempt_command()`, `strategies_path` | One command per strategy, run in its attempt directory, and a strategy table |
| Image | `export()`, `routed_artifact`, `bitstream_artifact`, `reports` | The bitstream from a kept attempt, its filename, and the reports `bitstream.json` lists |
| Timing gate | `criterion`, `timing_check` | The slacks an attempt keeps non-negative, and what `bitstream.json` records about the analysis |

`board_design()` in `scripts/build/system_platform.py` gives every backend the
same board top, clocks and inputs, plus timing constraints (`board.xdc`, or
`board.sdc` with `board.qsf` on Quartus platforms). A strategy table either
lists Vivado commands, as `scripts/vivado/strategies.toml` does, or lists
command-line options per strategy, as `scripts/placebo/strategies.toml` does;
the second form writes each attempt's `strategy.json`.

`scripts/build/implementation.py` runs synthesis, reuses an unchanged netlist
and unchanged attempts, and chooses between attempts from each attempt's exit
status, its routed artifact and its `timing.json`: worst `setup` and `hold` slack
over every constrained path, and `internal_setup` and `internal_hold` over
register-to-register paths, in ns. Each slack is a number, or `null` where no
path exists. A backend's `criterion` selects the slacks an attempt must keep
non-negative: `all` for `setup` and `hold`, or `setup` for a tool that
estimates setup slack only and writes `null` for hold. An attempt that fails
because timing missed writes `timing_miss.txt` and exits with status 1, with a
negative slack in `timing.json`; any other nonzero exit is a tool failure.
`scripts/placebo/attempt.py` and `scripts/openxc7/attempt.py` write these files
from their tools' reports.
SoC builds, gate-level simulation and programming use the Vivado scripts in
`scripts/vivado/` or the Quartus scripts in `scripts/quartus/` directly.
