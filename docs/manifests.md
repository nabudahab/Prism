# Manifest keys

Look up a key in a [manifest](glossary.md). The files you compose come first, then
the component files that describe each part; [configuration](configuration.md)
gives complete hardware examples.

Unknown keys in framework-defined tables fail with the manifest path, full key and
allowed keys for that table.

## Manifest kinds

| Kind | Supplied example | Keys |
| --- | --- | --- |
| SoC | `configs/duo.toml`, `configs/base.toml` | [SoC](#soc) |
| System | `configs/system.toml` | [System](#system) |
| Tile | `source/core_tiles/base/tile.toml` | [Tile](#tile) |
| Memory map | `source/soc/memory.toml` | [Memory map](#memory-map) |
| Core | `source/core_tiles/base/core.toml` | [Core components](#core-components), [core capabilities](#core-capabilities) |
| Cache | `source/caches/probed_data/component.toml` | [Cache components](#cache-components) |
| Fabric | `source/memory_fabrics/atomic_snoop/fabric.toml` | [Fabric and synthesis checks](#fabric-and-synthesis-checks) |
| Peripheral | `source/soc/peripherals/uart/component.toml` | [Peripheral components and registers](#peripheral-components-and-registers) |
| Assembly, storage and bus | `source/soc/component.toml`, `source/soc/memory/bram.toml`, `source/soc/buses/mmio.toml` | [Assembly, storage and buses](#assembly-storage-and-buses) |
| Platform | `source/platform/nexys_video/platform.toml` | [Platforms](#platforms) |
| Memory controller | `source/platform/nexys_video/mig/component.toml` | [Memory controllers](#memory-controllers) |
| Boot service, runtime and UART bridge | `boot/service.toml`, `boot/runtime.toml`, `source/system/uart_bridge/component.toml` | [Runtime, boot service and UART bridge](#runtime-boot-service-and-uart-bridge) |
| Bench description and case table | `testbench/soc/system_tb.toml` | [Bench](#bench) |
| Trap constants | `source/contracts/trap_causes.toml` | [Trap constants](#trap-constants) |

Every component kind also takes the [shared component keys](#shared-component-keys).

## Paths and inheritance

Every manifest path resolves relative to the file containing it, including SoC,
tile, component, memory-map register, platform, runtime and bench paths.

A SoC, system, component, platform or memory-map manifest can name one parent with
`extends = "<path>"`. Prism checks each file's keys on its own, then merges the
chain from the first parent down:

- A child table merges into the parent's table of the same name, key by key.
- A child value or array replaces the parent's value.
- A path keeps the folder of the file that declares it, so an inherited path still
  points where its parent meant.
- `<entry> = false` removes an inherited entry from SoC `[peripherals]` or from
  system `[socs]`, `[nets]`, `[uart_bridges]`, `[board.pins]` and `[board.spi]`. Removing an entry
  the parents do not declare is an error.

A cycle, a missing parent, or a required key missing after the merge fails with
the file path and key. A child has its own build directory even when it changes nothing.

## Files you compose

### SoC

| Key | Required | Meaning |
| --- | --- | --- |
| `name` | Yes | Output name; lowercase letters, digits, `_` or `-` |
| `[[tiles]]` | Yes | One [tile block](#tile-blocks) per kind of tile; more than one tile needs a tile-array fabric |
| `fabric` | Yes | Memory [fabric](glossary.md) manifest |
| `memory` | Yes | [Memory map](glossary.md) manifest |
| `assembly` | Yes | [SoC assembly](glossary.md) component |
| `boot_service` | Yes | [Boot service](glossary.md) manifest, or `false` for a SoC without one |
| `target_clock_mhz` | Yes | CPU clock for SoC synthesis, GLS and `sim APP=...`; positive MHz |
| `extends` | No | Parent SoC manifest |
| `files`, `include_dirs`, `test_dirs` | No | Extra sources, includes and [bench](glossary.md) search paths |
| `components.ram`, `.rom` | Yes | Storage components sized by the map |
| `components.system_bus`, `.peripheral_bus` | Yes | Bus components matching assembly interfaces |
| `peripherals.<device>` | Per device | One installed device; the key is its device name, an unreserved SystemVerilog identifier such as `gpio_a` |
| `peripherals.<device>.component` | Per device | Device component manifest |
| `peripherals.<device>.region` | No | Memory-map [region](glossary.md); default the device name |
| `peripherals.<device>.offset` | No | Byte offset inside the region; default 0 |
| `peripherals.<device>.connections` | For ports | Device port → SoC port names |
| `peripherals.<device>.interrupt` | No | Map interrupt source name; default the device name for an external interrupt and `"timer"` for the timer. `false` leaves the output unconnected |
| `peripherals.<device>.dma_requests` | No | Component request name → memory-map request name |

Install exactly the component roles required by the assembly.
Connect every device port once. The build generates each SoC port from the component's direction and width.
Choose SoC port names distinct from signals and instances in the SoC and its peripheral bank.
Inputs may share a name when their width, idle value and synchronization metadata match; outputs require distinct names.
Keep register banks disjoint and inside their regions.
Set `region` or `interrupt` only when they differ from the device name, such as
two devices that share one region at different offsets.
`"timer"` routes a timer component to the CPU timer input; an external interrupt
names a source in the map's `[interrupts]` table and needs an installed interrupt
controller.

The application SDK names each installed device by its device name in uppercase:
`PRISM_<NAME>` points at a bank with register descriptions, `PRISM_<NAME>_BASE`
is the region base plus `offset`, and a routed interrupt adds
`PRISM_IRQ_<NAME>_BIT`, `_MASK` and `_CLAIM_ID`. The unfiltered memory-map header
describes regions and uses each region's base.

The boot service manifest names the UART region and port roles it requires.
A SoC with `boot_service = false` has no boot service, so `make upload`,
`make sim APP=...` and UART bridges reject it.
A system's `[clocks]` sets the board clocks; `target_clock_mhz` does not change them.
Tile blocks fill the slots of a tile array in order, so slots can use different cores and ISAs.
Slot order assigns [hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts) IDs.
Software for the SoC uses the ISA profile that every slot implements; see
[Code for one hart's ISA](firmware.md#code-for-one-harts-isa).
The [multi-tile recipe](configuration.md#3-change-the-tile-count-or-fabric) gives its hardware choices.

#### Tile blocks

| Key | Required | Meaning |
| --- | --- | --- |
| `count` | No | Copies of this tile; default 1 |
| `core` | Yes | Core component manifest |
| `isa` | No | [ISA string](#core-components) for this tile's core; default the core manifest's |
| `core_settings` | No | Values for the core's [`[microarchitecture]`](#core-components) settings; others keep the core manifest's |
| `instruction_cache`, `data_cache` | Yes | Cache component manifest, `{ component = "<path>", settings = { ... } }`, or `false` for a direct fabric adapter |

Every tile gets its own copy of the caches it names. `settings` replaces values of the
cache's [settings](#cache-and-fabric-settings); others keep the cache manifest's.
The [tile rules](#tile) apply to the core and caches of a block. A manifest that
declares `[[tiles]]` replaces every inherited block.

A SoC manifest can also name [tile manifests](#tile): `tile` with `num_tiles` copies
(default 1), or a `tiles` list of paths with one entry per slot. Use one form in a
manifest. Setting `tiles` or `[[tiles]]` drops an inherited `tile` and `num_tiles`, and
setting `tile` drops inherited `tiles`. Over one inherited block, `num_tiles` replaces
its `count`, and `tile` keeps that count. To change a tile manifest to a block, copy its
`core` and cache lines into `[[tiles]]`, make their paths relative to the SoC manifest
and replace `num_tiles` with `count`.

DMA request bindings name outputs from the component's `[dma_requests.<name>]`
tables. Each bound line needs a unique driver, a name in the memory map's
`[dma_requests]` and an installed DMA controller. Unbound outputs stay internal;
unbound lines are low and absent from the controller's connected-line mask.
Device and request-output names must produce unique `<device>_<output>_request`
signal names, including unbound outputs.
A bus-master peripheral requires a matching fabric `interfaces.master` and
`integration.master_count_parameter = "NUM_MASTERS"`. On a one-tile fabric, the
tile's data cache must also declare `interfaces.coherent`, because the fabric
snoops it for master beats. The [DMA recipe](dma.md#add-it-to-your-soc-manifest)
works on both supplied fabrics.

### System

| Key | Required | Meaning |
| --- | --- | --- |
| `name` | Yes | Output name; lowercase letters, digits, `_` or `-` |
| `extends` | No | Parent [system](glossary.md) manifest |
| `comparative` | No | Require matching maps/devices; default true |
| `clocks.<domain>` | Yes | Requested MHz; integer or decimal. The board must realize it ([supported rates](configuration.md#6-change-the-cpu-clock)). |
| `socs.<instance>.manifest` | Per SoC | SoC manifest |
| `socs.<instance>.clock` | Per SoC | CPU domain name |
| `socs.<instance>.peripheral_clock` | Per SoC | Peripheral domain name. Its rate must satisfy the components using it. |
| `socs.<instance>.tile_clocks` | No | One domain name per tile slot, in slot order; default every tile on `clock` |
| `socs.<instance>.device_clocks` | No | Device name → domain name; default every device on `peripheral_clock` |
| `nets.<name>.direction` | Per net | `"input"` or `"output"` |
| `nets.<name>.width` | No | Signal width; default 1 |
| `nets.<name>.to` | Input net | Receiving `<instance>.<port>` endpoints |
| `nets.<name>.from` | Output net | Driving endpoint |
| `nets.<name>.sample_clock` | No | Shared input level-sampling domain |
| `uart_bridges.<name>.component` | Per bridge | Bridge component manifest |
| `uart_bridges.<name>.targets` | Per bridge | 1–32 unique SoC instances in packet-mask order; each SoC joins at most one bridge |
| `board.platform` | Yes | Platform directory name under `source/platform/` |
| `board.pins.<name>.resource` | No | Physical resource; default the entry name |
| `board.pins.<name>.input` | One of input, output, drive_low | Input endpoint or net |
| `board.pins.<name>.output` | One of input, output, drive_low | Output endpoint or net |
| `board.pins.<name>.enable` | No | Output-enable endpoint; requires `output` |
| `board.pins.<name>.drive_low` | No | Open-drain drive request; requires `input` |
| `board.pins.<name>.bit` | No | First physical signal; default 0 |
| `board.pins.<name>.source_bit` | No | First logical bit; default 0 |
| `board.pins.<name>.width` | No | Slice width; default remaining logical bits |
| `board.spi."<soc>.<device>".min_divider` | No | Minimum firmware DIVIDER, 1–4294967295; default 1 |
| `board.spi."<soc>.<device>".input_delay_ns` | For SPI inputs on pins | Maximum device and clock/data trace return delay; nonnegative and below the shortest SCK half-period |
| `board.adc.resource` | For ADC | Analog resource, `"jxadc"` on Nexys Video |
| `board.adc.peripheral` | For ADC | Installed consumer, such as `"mcu.adc"` |
| `board.memory.soc` | For external RAM | SoC instance whose RAM declares `prism_external_ram64_v1` |
| `board.memory.controller` | For external RAM | [Memory controller](#memory-controllers) component manifest |

A system names its board even for one SoC. Endpoint names are `<instance>.<port>` or `<bridge>.rx`/`.tx`.
A pin routed directly to an endpoint takes the width of that SoC port.
Direct SoC endpoints generate logical signal names by joining the instance and port with `_`.
If two endpoints generate the same name, define a distinct net name in `[nets]`
for one endpoint and use it in `[board.pins]`.
A UART bridge runs in the peripheral domain its targets share; targets in
different peripheral domains, or a target with `boot_service = false`, fail the check.
An output net names one output in `from`. An input net lists one or more inputs
of the net's width in `to`. To share one sampled input level, set `sample_clock`
to the peripheral domain common to its receivers. Each peripheral input routed
to a pin needs `asynchronous_input = true` or the SPI return timing contract.

`tile_clocks` lists exactly one `[clocks]` domain for each tile the SoC manifest
resolves. A tile on a domain other than `clock` connects through a
[tile clock crossing](interfaces.md#tile-clock-crossing), so the SoC's assembly
must list the fabric's `interfaces.cache` and `interfaces.coherent` IDs in
`tile_clock_crossing.interfaces` and the fabric must declare
`capabilities.paced_line_beats = true`. Each such domain gets its own tile reset,
which a UART bridge target gates like its CPU reset. The boot service's
`clock_hz` is the realized rate of tile 0's domain, because hart 0 runs it.

`device_clocks` names installed devices of the SoC manifest. On a domain other
than `peripheral_clock`, a device may connect only through its registers, an
`external` interrupt, a `bus_master` port and received DMA request lines. A device
with `connections` or bound `dma_requests` stays on `peripheral_clock`, as do a
`timer` interrupt source, an interrupt controller, a reset source and a device
with `serial_enable`. The component's `peripheral_clock` limits apply to the
domain the device runs on. A UART bridge target gates each such domain's reset.

Domains of one rate in `[clocks]` [merge into the first of them](configuration.md#share-one-clock)
before these keys take effect. The domain that an external memory controller
drives never merges. `merged_clocks` in the generated `manifest.json` records
each merge.

`drive_low` uses a bidirectional resource with `input` and replaces
`output`/`enable`; fit external pull-ups. SPI returning inputs require a
`[board.spi]` entry for their controller and a physically driven SCK. QSPI input,
output and enable bind to the same pads. Firmware keeps DIVIDER at or above
`min_divider`, including live writes during transfers. The return budget is
shorter than the minimum SCK half-period, the peripheral clock period times
`min_divider`. ADC binds the complete sample/control bundle to one installed
consumer; its analog resource is reserved from digital pin bindings.
`[board.memory]` binds one SoC's external RAM to a board memory controller. The
controller clocks that SoC's CPU domain, so set the domain's `[clocks]` rate to
the controller's `user_hz` in MHz ([controller signals and reset](interfaces.md#external-ram-controller)).
[Connect signals to board pins](fpga.md#4-connect-signals-to-board-pins) gives the
rules for sharing a connector, and [UART bridge rules](uart_upload.md#3-upload-to-several-socs)
cover bridge targets.

### Tile

A tile manifest describes one core and its caches for a component's benches
([`test_tile`](#shared-component-keys)) and [`make prove`](verification.md#prove-your-own-core).

| Key | Required | Meaning |
| --- | --- | --- |
| `name` | Yes | Tile name in software metadata |
| `core` | Yes | Core component manifest |
| `instruction_cache` | Yes | Instruction-cache component path or `false` for a direct fabric adapter |
| `data_cache` | Yes | Data-cache component path or `false` for a direct fabric adapter |
| `capabilities` | No | `benchmark_parameters` and `benchmark_profile_prefix`, which replace the core's [`[benchmark]`](#core-components) values |

If the core adapter declares both `interfaces.instruction` and `interfaces.data`,
name a component for each channel. For an uncached channel, name a transport
component with `capabilities.allocates_lines = false`. This flag also keeps the
channel's cache-presence macro clear. The flag defaults to true.
A core adapter that drives the fabric directly sets both cache choices to `false`.
Tile-array fabrics require both core-side channels; use a fabric with a single
tile port, such as `direct`, for a direct fabric adapter.
A cache component declares the corresponding
`entrypoints.instruction_cache` or `entrypoints.data_cache`, its core-facing `interfaces.instruction`
or `interfaces.data`, and `interfaces.fabric`. Its `[microarchitecture]` table sets
configurable geometry and queue capacity; its SV package derives the types.
The core and cache interface IDs must agree. A data cache that declares `interfaces.coherent`
needs a core with the same `interfaces.coherent`. [Change caches](configuration.md#change-caches) gives the recipe.

### Memory map

| Key | Required | Meaning |
| --- | --- | --- |
| `extends` | No | Parent memory-map manifest |
| `rom_base`, `ram_base` | Yes | Eight-byte-aligned storage origins |
| `rom_bytes`, `ram_bytes` | Yes | Installed bytes; positive multiples of eight |
| `rom_reserved_bytes`, `ram_reserved_bytes` | Yes | Decoded windows; at least installed sizes |
| `interrupts.<source>` | For a routed interrupt | Lowercase identifier → unique source number, 0–31. The number is the source's priority index; its claim ID is the number plus 1 |
| `dma_requests.<name>` | For DMA pacing | Unique request number, 1–31; 0 means unpaced |
| `exempt.<block>` | With a watchdog | `{ bit, region, offset = 0 }`; unique bit and address. `offset` is a multiple of 8 inside the region; `region` must satisfy the reset source's `exemptions` rules |
| `mmio.base`, `mmio.bytes` | Yes | Aperture base and positive byte length |
| `mmio.peripheral_stride` | Yes | Positive stride in bytes |
| `mmio.regions.<region>.base` | Per region | First byte inside the aperture |
| `mmio.regions.<region>.bytes` | Per region | Positive region length in bytes |
| `mmio.regions.<region>.registers` | No | Peripheral component with register descriptions |
| `mmio.regions.<region>.status` | No | Descriptive metadata |
| `mmio.regions.<region>.description` | No | Region purpose |

Storage windows and the MMIO aperture must be disjoint and fit the 32-bit address space.
Regions are disjoint, and region names are lowercase identifiers other than `ram`,
`boot_rom` and `mmio`.
The SoC assembly and its selected components can require specific regions and slot geometry.

| Component key | Required | Meaning |
| --- | --- | --- |
| `mmio_requirements.required_regions` | No | Unique region names the map must define |
| `mmio_requirements.slot_bytes` | No | Required stride and region size in bytes. Aperture base, aperture size and region bases must align to this size. |

A region reserves addresses; a SoC peripheral block installs hardware.
When a SoC installs a watchdog, each device it can preserve needs an `[exempt]`
entry; `make check` prints the missing line with the lowest unused bit
([Add a device](configuration.md#add-a-device)).
DMA request names use lowercase letters, digits and underscores, starting with a
letter; [DMA](dma.md) lists the supplied numbers. The C header exports `PRISM_DMA_REQUEST_<NAME>`; an application SDK includes only
requests bound in its SoC. A request number is separate from an interrupt source number.
[Memory map rules](memory.md#memory-map-rules) apply before you change its addresses or sizes.

A memory map can use `extends` to inherit address reservations, register
descriptions and interrupt assignments while changing `ram_bytes`. Relative
register paths resolve at the manifest that declares them.

## Component files

### Shared component keys

Component manifests live beside their component's `rtl/` directory.
A component may add any keys and TOML values to `[capabilities]`, including nested tables and arrays; Prism checks types only for the fields it uses.

| Key | Required | Meaning |
| --- | --- | --- |
| `name` | By kind | Component name |
| `extends` | No | Parent component manifest |
| `dependencies` | No | Component manifests; dependencies compile first |
| `files` | For core inventory | Source and header inventory |
| `include_dirs` | No | Include search directories |
| `test_dirs` | No | Bench search directories |
| `unit_tests` | No | Bench modules in this component's `test_dirs` |
| `covered_by` | No | Table mapping module names to the enclosing bench module that tests them |
| `examples` | No | C files that the suite compiles |
| `[[bench_roles]]` | No | Ordered [bench roles](glossary.md). Each has a unique lowercase identifier `name` and a `pins` table mapping component ports to bench signal names. Use `pins = {}` for a role without pins. |
| `test_tile` | No | Tile manifest that supplies the core and cache context |
| `test_soc` | No | SoC manifest that supplies the fabric, memory map and peripherals of the tile context |
| `test_tile_benches` | No | Bench modules selected from the tile context for this component suite. Defaults to its `unit_tests`. |
| `test_runners` | No | Array of Python scripts that the suite runs |
| `lint_waivers` | No | [Verilator warning](https://verilator.org/guide/latest/warnings.html) names waived in core lint and standalone component benches |
| `verification` | Caches and fabrics | Check TOML path; see [fabric and synthesis checks](#fabric-and-synthesis-checks) |
| `entrypoints.<entry>.top` | Per entry | RTL module identifier |
| `entrypoints.<entry>.files` | Per entry | Nonempty compilation-unit list |
| `entrypoints.<entry>.dependencies` | No | Replaces the component dependency list for that entry |
| `entrypoints.<entry>.constraints` | No | XDC files a platform entry point adds to its build |
| `entrypoints.memory_primitive` | Memory primitives | The primitive's module and its one portable source file, which `files` also lists |
| `[generator]` | No | Upstream program that writes some of the component's Verilog; see [generated sources](#generated-sources) |
| `[memory_primitives]` | Architecture manifests | Table from each primitive's module name to a source file, or `"portable"`; see [architecture manifests](#architecture-manifests) |

Shared dependencies compile once. Missing files and dependency cycles fail checks.
The assembly supplies framework bench paths. Selected components add their own bench paths.
Use a full `BENCH` path to run a bench outside those paths.

Standalone unit benches use the component's single entry point. In a component
with several entry points, each bench compiles the entry point whose `top` is the
bench name without `_tb`, such as `mmio_cdc` for `mmio_cdc_tb`.
A bench's own directory is on its include path, so a test-only device model kept
beside the bench is included by the bench and stays out of `files`.

A core or cache bench runs on its own when its name without `_tb` is the `top` of
one of its entry points other than `tile`, `core`, `instruction_cache` and
`data_cache`. Hazard3's `ahb_to_blocking_tb` and `cache_adapter_tb` run this way. If
several of those entry points match, the run stops and lists them. The
bench compiles the matching entry point with the supplied memory map in the component's suite,
in a SoC suite and with `BENCH`, whatever caches the SoC selects. It needs no
`test_tile`. The component's other benches run in a tile.

A SoC suite runs the `unit_tests` of each component its design uses, once each,
dependencies first. It follows the `dependencies` of the entry point the SoC
selects, so an entry point's own list leaves a component that only the
component's benches need, such as `probed_data`'s test fabric, out of the SoC suite.

`test_tile` is relative to the component. A core or cache manifest with that
key runs its other benches in that tile with the tested core or matching cache
installed. The context uses `testbench/soc/component_test.toml` unless the
component supplies `test_soc`, and it has no boot service. A tile context whose
core needs an uninitialized submodule prints `SKIP` with its
initialization command. The component's runners check their own prerequisites.

After the benches, the suite compiles each file in `examples` as C with the RISC-V
GCC, without linking it, and prints `PASS example <path>`. The include path holds
the `prism_memory_map.h` of the supplied memory map, `source/soc/memory.toml`, and
`firmware/include`. An example is freestanding C11 that compiles without warnings
for the `ilp32` ABI and `rv32i_zicsr_zifencei`, which has the CSR and FENCE.I
instructions that `riscv.h` uses. The check doesn't use a SoC's own ISA, ABI or memory
map. A missing RISC-V GCC stops the suite.

Each `[[test_runners]]` entry names a `script` relative to the manifest. Prism runs it
from the repository root with its `arguments`, then `--output DIR`. `requires` lists
prerequisites. `verilator` and `riscv-gcc` are required: when either is missing, the
command fails, even if an optional prerequisite is also missing. `vivado`, `questa` and `spike`
are optional: when only optional prerequisites are missing, Prism skips the runner
with a `SKIP` line. `spike` means the [Spike reference tools](verification.md#set-up-spike).
For a runner that accepts `--system`, set `system` to a system manifest
relative to the component. Prism supplies that path to the runner and skips
it if any selected core needs an uninitialized submodule. The Nexys Video platform
manifest checks a synthesized system this way:

```toml
[[test_runners]]
script = "../../../verification/check_system_netlist.py"
system = "../../../verification/configs/system_uart_bridge.toml"
requires = ["verilator", "riscv-gcc", "vivado"]
```

### Generated sources

A component can use Verilog that an upstream project generates from another
language, as [RayFlex](rayflex.md) does. Its `[generator]` table pins the project,
the tools and the result, so every build compiles the same Verilog.

| Key | Required | Meaning |
| --- | --- | --- |
| `generator.repository`, `.commit` | Yes | Git repository URL and full 40-digit commit |
| `generator.host` | Yes | System and machine that the tools run on, such as `linux-x86_64` |
| `generator.downloads.url`, `.sha256` | Per tool | Address and SHA-256 of a file the commands use |
| `generator.downloads.unpack` | No | Directory name to unpack a tar archive into |
| `generator.commands` | Yes | Commands to run in order, each an array of a program and its arguments |
| `generator.inputs` | No | The component's own files that the commands read |
| `generator.outputs` | Yes | Table from each generated `.v` or `.sv` file to its SHA-256 |
| `generator.notices` | Yes | Upstream licence files to keep beside the outputs |

The commands run in an empty directory and find programs only in `/usr/bin`,
`/bin` and the downloads. An argument can name a location in braces: `{source}` is
the upstream checkout, `{downloads}` holds the downloaded files, `{output}` takes the
outputs and `{component}` is the component's directory. An argument that starts with
`glob:`, such as `glob:{source}/hdl/*.v`, becomes the sorted list of matching files.

The outputs compile before the component's `files`; leave them out of `files` and
`entrypoints`. Commands that resolve a hardware manifest, including `check`, produce
them when they are absent.

To move to another upstream revision, change `generator.commit` and any tool
versions that the project changed, then run the component's suite. It stops
with the SHA-256 of the new file. Review that file's ports, store the new value in
`generator.outputs` and run the suite again.

### Core components

| Key | Required | Meaning |
| --- | --- | --- |
| `uarch` | Yes | The core's `rtl/packages/core_uarch_pkg.vh` |
| `isa` | For generated ISA flags | Default lowercase RV32 compiler profile. If omitted, the package supplies the profile. |
| `[microarchitecture]` | No | Defaults of the named integer, boolean or string settings |
| `interfaces.cache`, `.report` | Yes | Fabric and retirement interface IDs |
| `interfaces.instruction`, `.data` | For cache attachment | Core-facing cache interface IDs |
| `interfaces.coherent` | For a coherent data cache | Coherent interface the tile connects to its data cache |
| `entrypoints.tile` | Yes | Tile adapter sources and top. Connects selected caches or drives the fabric directly. |
| `entrypoints.core` | No | Private core sources and top |
| `entrypoints.core.interface` | No | Descriptive label of the private boundary |
| `entrypoints.core_synthesis` | For core synthesis | Flat core wrapper sources and top |
| `entrypoints.core_gate_level` | For core GLS | Bench sources and top |
| `entrypoints.core_gate_level.boundary` | No | `registered` or `same_cycle`; default `registered` |
| `integration.defines` | No | RTL defines for this component, such as the [benchmark probes](verification.md#measure-a-benchmark) |
| `integration.data_cache_instance` | No | Dotted instance path of the data cache below the tile's entry module, such as `data_cache`; benches reach slot n's cache through `PRISM_SLOT<n>_DCACHE` |
| `benchmark.parameters` | No | Elaboration overrides for the SoC counter benchmark, read from slot 0's core on a tile array |
| `benchmark.profile_prefix` | No | Prefix of the line of named counters that those overrides enable; its cycle count matches the firmware measurement |
| `retirement_stream` | Yes | Whether the tile publishes retirement records |
| `unit_full_sources` | No | Use the complete SoC source set in place of the private unit list |
| `[proof]` | For `make prove` | How to [prove the core's instructions](verification.md#prove-your-own-core); needs `retirement_stream = true` |
| `proof.cycles` | With `[proof]` | Cycles after reset that each check covers, 1 to 127 |
| `proof.tile` | No | Tile manifest to prove; default `test_tile` |
| `proof.stand_ins` | With the M extension | Directory of files that replace the core's multiplier and divider files of the same name |
| `[vendor]` | Upstream cores | Pinned sources for this core's generated build copies |
| `vendor.submodule` | With `[vendor]` | Git submodule path relative to the declaring manifest |
| `vendor.hdl` | With `[vendor]` | HDL tree inside the submodule, or `"."` for its root |
| `vendor.file_list` | If `vendor.files` is absent | Pinned list in `vendor.hdl`, one `file <path>` or bare path per source |
| `vendor.files` | If `vendor.file_list` is absent | Ordered list of source paths inside `vendor.hdl` |
| `vendor.include_dirs` | No | Include directories inside `vendor.hdl`. Use `"."` for the HDL root. |

Prism uses the parent Git index's submodule commit and copies the HDL tree
unmodified to `vendor/<core name>/` in the generated directory. The host
component `name` supplies that directory name. Simulation keeps the source order
in `vendor.files` or `vendor.file_list` so compiler directives take effect in
the order you specify. `vendor.include_dirs` supplies
the compiler search paths, including when the upstream file list contains
`include` directives. Upstream sources cannot depend on Prism macros or headers.

A tile array or a system can hold several upstream cores. Cores with the same
HDL tree, source list and include directories share one copy. The first slot or
SoC instance with `[vendor]` sources supplies the first tree, which compiles
unmodified. Every other tree compiles from
`vendor/<core name>/upstream<n>.v` (or `.sv`), a copy that Prism preprocesses with
that tree's own headers and macros. Its modules, interfaces, packages and
primitives take the prefix `prism_upstream<n>_`, with n counted from 1, so two
trees may use the same names. Instance, port and signal names stay the same, and
the core's adapter names upstream modules as the upstream source does.

An upstream tree can compile beside another when its sources:

- declare functions, types and parameters inside modules, interfaces and
  packages, because the whole build shares names declared outside them;
- start each hierarchical path at an instance name, because module names change;
- detect synthesis with `SYNTHESIS`, because macros that a synthesis tool
  predefines for itself have no effect in a renamed copy.

A configurable core declares its default ISA with `isa = "rv32imac_zicsr_zifencei"`.
Start with `rv32i`, `rv32e` or `rv32g`, then put single-letter extensions in
canonical order and separate named `z`, `s` and `x` extensions with underscores.
Use each extension once and omit version suffixes. The `g` shorthand supplies
`i`, `m`, `a`, `f`, `d`, `zicsr` and `zifencei`.
The generated `core_config.vh` supplies `PRISM_ISA_M` and other extension flags.
Base and Minor bind `M_EXTENSION` to that flag. Base, Minor and Singlecycle bind `E_EXTENSION`
to `PRISM_ISA_E`; use `rv32e` instead of `rv32i` for sixteen integer registers.
Base and Singlecycle bind `A_EXTENSION` to `PRISM_ISA_A`. All three bind `C_EXTENSION` to
`PRISM_ISA_C`; add `a` or `c` after the other extension letters, in the order
`m`, `a`, `c`, for atomic or 16-bit instructions.
Hazard3 binds its standard extension parameters to the ISA flags. B enables
Zba, Zbb and Zbs together, and the native ISA reports B when all three are
enabled. Its boolean `[microarchitecture]` settings `U_MODE`, `XH3BEXTM`,
`XH3IRQ`, `XH3PMPM` and `XH3POWER` select U mode and the optional custom
extensions. Keep `capabilities.privilege_modes` consistent with `U_MODE`.
`[microarchitecture]` supplies values such as `DIV_BITS = 3`, Base's `AMO_ALU_CYCLES = 1` and the LR/SC
reservation size `RESERVATION_BYTES = 4`. A package consumes a setting through its generated macro, such as

```systemverilog
parameter int DIV_BITS = `PRISM_CORE_DIV_BITS;
```

A core can declare `[microarchitecture_options]` to constrain its keys.
When present, each setting needs a declared domain and a value or default.
Use `range` for inclusive integer bounds, `values` for a list of integer or
identifier choices, or `type = "boolean"` for a switch. Core string choices
produce quoted SystemVerilog literals. See [Base prediction](configuration.md#choose-base-branch-prediction).

The package defines `ISA_MARCH`, `ISA_EXTENSIONS` and `ISA_CUSTOM_EXTENSIONS` as
constant expressions of the parameters used by the RTL. Verilator evaluates them for
native capability checks. Each MISA bit must match the package's ISA, the
declared S and U privilege modes or the presence of custom extensions, as
appropriate. Verilator also evaluates a package's `RESERVATION_BYTES`, when it
declares one, so Prism's Spike comparison reserves the same block, and its
`RETIREMENT_LANES`, the maximum number of records the core can publish in one
cycle (1 when the package omits it), which sizes each hart's
[retirement report](interfaces.md#retirement-report). Declare both as `int`
constants: Prism accepts only a 32-bit value, and a lane count of at least 1. A requested
`isa` must be a subset of the elaborated native ISA, including implied extensions
such as `zmmul` on a core with M. SDK compiler flags use the requested profile.
Base, Minor and Hazard3 use the generated M flag to include or remove multiply and
divide instruction support, and Base, Singlecycle, Minor and Hazard3 use the C flag to
select 16-bit fetch and decode logic. Without `[microarchitecture_options]`, every
setting must name a macro that the package reads; any other name is an error. List exactly one
`core_uarch_pkg.vh` in the source inventory and include paths; `uarch` must name
it. Base rejects an `EXTENSIONS` override that differs from that package.

Core GLS lists exactly one bench file named after its top. A `same_cycle` bench uses functional or routed mode.
The [core tutorial](adding-a-core.md) shows the minimum integration.

### Core capabilities

| Key under `capabilities` | Required | Meaning |
| --- | --- | --- |
| `status` | Yes | `implemented` or `partial` |
| `xlen` | Yes | 32 |
| `native_extensions` | Derived | Extensions evaluated from the core package |
| `compiler_march` | Derived | Requested ISA validated against hardware |
| `native_march` | Derived | Elaborated hardware ISA |
| `compiler_abi` | No | E uses `ilp32e`. I defaults to `ilp32`. `ilp32f` requires F. `ilp32d` requires D. |
| `benchmark_counters` | For counter benchmarks | `true` when writing zero to `mcountinhibit` is legal in M-mode and `mcycle` and `minstret` count afterward. |
| `performance_profile` | For `PROFILE=1` | `true` with `PRISM_PROBE_PERFORMANCE` in `integration.defines` and a [`core_performance_probe.svh` binding](verification.md#profile-another-core) in the core's include path. |
| `evidence` | Yes | Nonempty component-relative source list |
| `limitations` | Yes | Behavior constraints; empty list permitted |
| `mmio` | For a boot service | `"implemented"` |
| `validated_execution_contracts` | For a boot service | Includes the boot service's required execution behavior |
| `privilege_modes`, `interrupt_inputs` | No | Supported privilege modes and IRQ inputs |
| `instruction_access_faults`, `data_access_faults` | No | Integrated fault delivery flags |
| `shared_memory_atomics` | For A with several tiles | `true` when LR/SC and AMOs stay atomic against other harts |
| `private_unit_sources` | No | Component-relative sources for private unit runs and lint. Defaults to the SoC source closure. |
| `boot_hart_probe` | No | The boot-hart fixture can observe the core's sleeping WFI signal. |
| `trap_state_probe` | No | The assembly trap fixture can read the core's entry CSRs and PC through its probe paths, and prints them when a case times out. |
| `validated_trap_programs` | No | The raw RAM trap programs have verified the core's trap results and retirement records. |
| `validated_instruction_fault_isolation` | No | Fetching from an unmapped address records the fault address in `mtval` without issuing an MMIO request. |
| `validated_timer_wfi_resume` | No | The `application_wfi` case of `system_tb` verifies timer wake from WFI, the exact resume PC and wake with global MIE clear. |
| `custom_extensions` | Derived | Vendor extension names evaluated from the package |
| `reservation_bytes` | Derived | `RESERVATION_BYTES` evaluated from the package, when it declares one |
| `retirement_lanes` | Derived | `RETIREMENT_LANES` evaluated from the package, or 1 |

The manifest supplies reviewed behavior, limitation text and the requested
compiler ISA. The core package supplies native extension lists used to validate
that request. Runtime and boot service requirements are checked against that
derived extension set.

### Cache components

The supplied cores connect cache ports by position. In your instruction
cache, put `clk`, `n_rst`, `icache_if.cache` and `cache_fabric_if.icache` in that
order. A data cache takes `clk`, `n_rst`, `dcache_if.cache`, `cache_fabric_if.dcache`
and `coherent_bus_if.cache`. Include the fifth port on a private data cache too.
The manifest's `interfaces.coherent` key declares participation in a coherent array.
See the [core and cache channels](interfaces.md#core-and-cache-channels).

Each selected cache sets `verification` to a component-relative TOML path. In that
file set `cache_boundary = false` for a transport without a registered boundary.
When both caches set it to `true`, the build uses the data cache's
[registered boundary checks](#fabric-and-synthesis-checks).

A component can declare [formal checks](verification.md#prove-data-cache-snoop-responses)
for `make prove`.

| Key | Required | Meaning |
| --- | --- | --- |
| `proof.sby` | For component proof tasks | Component-relative SymbiYosys file with named tasks |
| `proof.soc` | With `proof.sby` | Component-relative SoC manifest that supplies the fixture layout |

The proof runner reads the task names from the SymbiYosys file. In that file,
use `{generated}` to name generated inputs from the layout's first tile.
Other paths in `[files]` are relative to the repository root.

These keys describe a cache:

| Key | Required | Meaning |
| --- | --- | --- |
| `microarchitecture.COHERENCE_PROTOCOL` | Line-allocating coherent caches | Identifier the fabric supports. Supply a value or define a component default. |
| `microarchitecture.DIDX_W` | Supplied allocating data caches | Log2 set count |
| `microarchitecture.DWAYS` | Supplied allocating data caches | Lines per set, a power of two |
| `microarchitecture.DLINE_BYTES` | Supplied allocating data caches | Line size, a power of two of at least 8 bytes |
| `microarchitecture.REPLACEMENT_POLICY` | No | `TREE_PLRU` (default), `LRU`, `FIFO` or `RANDOM` |
| `microarchitecture.PLRU_LEVELS` | No | [Tree level sizes](configuration.md#choose-a-replacement-policy) for `TREE_PLRU`. Omit for binary fanout. |
| `microarchitecture.RANDOM_SEED` | No | Nonzero 16-bit seed, default 1 |
| `microarchitecture.STORE_QUEUE_SIZE` | `probed_data` | Queue entries. Zero removes the queue. |
| `microarchitecture.IIDX_W` | Supplied allocating instruction cache | Log2 set count |
| `microarchitecture.IWAYS` | Supplied allocating instruction cache | Lines per set, a power of two |
| `microarchitecture.ILINE_BYTES` | Supplied allocating instruction cache | Line size, a power of two of at least 8 bytes |
| `interfaces.coherent` | For a protocol setting | Cache's coherence sideband interface ID |
| `capabilities.coherence` | Coherent cache | Protocols implemented by its RTL |
| `capabilities.allocates_lines` | No | Boolean; `false` identifies a nonallocating transport; defaults to `true` |
| `capabilities.store_queue` | No | Boolean. `true` identifies a cache with a store queue. |
| `entrypoints.<entry>.integration.defines` | No | RTL defines for a tile that selects this `instruction_cache` or `data_cache` entry point, such as the [benchmark probes](verification.md#measure-a-benchmark) or the names of a [direct connection](interfaces.md#direct-connection) |

A data cache can declare `PRISM_PROBE_STORE_QUEUE` for its simulation
entry point and supply `store_queue_performance_probe.svh` in its include
path for queue waits in the [performance profile](verification.md#profile-stalls-and-compare-runs).

`probed_data` and `nonblocking_data` read `COHERENCE_PROTOCOL` through
`PRISM_DCACHE_COHERENCE_PROTOCOL` in the generated `dcache_config.vh`. Both
accept `"MSI"` and `"MESI"` and default to `"MESI"`.
A cache that offers this setting must declare `interfaces.coherent` and allocate
lines. A coherent transport with `allocates_lines = false` records a null protocol.
An inherited cache manifest keeps each source, include, check and runner path
relative to the file containing that path.
Cache packages read each setting as `PRISM_DCACHE_<KEY>` from the generated
`dcache_config.vh` or `PRISM_ICACHE_<KEY>` from `icache_config.vh`, and derive
index, offset and tag types from it. The build reads a cache's geometry from the
`<P>IDX_W`, `<P>WAYS` and `<P>LINE_BYTES` settings, where `<P>` is `D` or `I`.
The address layout must leave a tag bit, and each line must contain a power-of-two
number of eight-byte beats. Storage regions must start and end on line boundaries.
Allocating coherent caches on one fabric agree on their line size, which the
fabric must support. The shared size reaches the coherence contract, clock
crossing and reservation invalidation through `coherence_config.vh`.
Each tile-array slot uses its own cache manifest and generated headers. The array
defines a name from a cache entry point's `integration.defines` only when the
selected cache entry points of every slot declare it, even when the core declares it too.
It defines a core's `integration.defines` name only when every slot's core declares it.
Every slot's own names stay available as `PRISM_SLOT<n>_<NAME>` without the
`PRISM_` prefix, beside `PRISM_SLOT<n>_EXTENSIONS`, that slot's MISA extension
bits. `PRISM_CORE_EXTENSIONS` holds the bits every slot sets, bit n of
`PRISM_RETIREMENT_HARTS` is set when hart n writes retirement records, and
`PRISM_RETIREMENT_LANES` is the largest slot's `retirement_lanes`.
The same settings reach lint, simulation, component tests
and synthesis. See [Choose the coherence protocol](memory.md#choose-the-coherence-protocol).

### Cache and fabric settings

Give every cache or fabric setting that RTL reads a `[microarchitecture_options.<NAME>]`
table in its component manifest. Put requested values in `[microarchitecture]`.

| Key in each option table | Required | Meaning |
| --- | --- | --- |
| `range` | One of `range`, `values`, `type` | Two inclusive integer bounds, low to high. Renders as a decimal integer. |
| `values` | One of `range`, `values`, `type` | Nonempty array of unique SystemVerilog identifiers, or of unique integers. Renders as an unquoted identifier or a decimal integer. |
| `type` | One of `range`, `values`, `type` | `"boolean"` emits `1'b0` or `1'b1`. `"tree_levels"` emits the sum of strictly increasing powers of two from 2 through 2³⁰ as a bit mask. |
| `default` | No | Valid value used when `[microarchitecture]` omits the setting |

Option names are unreserved SystemVerilog identifiers. `CONFIG_VH` is reserved for
the header guard. An option with neither a requested value nor a default emits no
macro. A component with no settings can omit both tables.

### Fabric and synthesis checks

| Key | Required | Meaning |
| --- | --- | --- |
| `max_tiles` | Fabric with a single tile port | Maximum compatible tile count |
| `integration.tile_array` | Array fabric | `true`: one cache port per slot and a generated tile cluster |
| `integration.tile_count_parameter` | Array fabric | `"NUM_TILES"` |
| `interfaces.coherent` | Coherent array fabric | Interface ID required on every slot's data cache |
| `interfaces.master` | For bus masters | Peripheral master interface ID, `prism_mmio64_v1` |
| `integration.master_count_parameter` | For bus masters | `"NUM_MASTERS"`; number of installed master ports |
| `capabilities.coherence` | Coherent fabric | Protocol identifiers the fabric supports |
| `capabilities.coherent_line_bytes` | Snooping fabric | Fixed coherent line size in bytes, or the default with no allocating cache when the fabric supports several sizes |
| `capabilities.coherent_line_sizes` | No | Supported coherent line sizes in bytes, including the default. The allocating caches select one. |
| `capabilities.paced_line_beats` | For tile clocks | `true` when each write-back beat after the first waits for the requester's `data_write` ([coherent bus](interfaces.md#coherent-bus)) |
| `microarchitecture.CLEAN_LINE_SOURCE` | `atomic_snoop` | `"FROM_MEMORY"` or `"FROM_PEER"` |
| `microarchitecture.REGISTERED_REQUEST` | `atomic_snoop` | Boolean; capture each selected beat before memory |
| `microarchitecture.REGISTERED_RESPONSE` | `atomic_snoop` | Boolean; deliver each saved completion one cycle later |
| `interfaces.cache`, `.memory` | Fabric | Tile-side and memory-side interface IDs |
| `entrypoints.fabric` | Fabric | Sources and top |
| `cache_boundary` | Cache check | Enable registered-cache audit |
| `data_request_bits` | Registered cache check | Positive request-register bit count |
| `response_capture_registers` | No | Response-register selectors |
| `stateless_controller` | Fabric check | Require combinational controller |

The last four keys belong in the check TOML that a component's `verification` key
names, not in the component manifest.

A coherent array fabric is the snooping bus itself. Its positional ports are `clk`,
`n_rst`, `cache_bus[NUM_TILES]`, `coherent[NUM_TILES]`, an optional `masters` array
when the master-count key is present, then the memory interface. A one-tile fabric
with the master-count key takes `clk`, `n_rst`, the tile's `cache_bus`, its
`coherent` port, `masters`, then the memory interface; without the key it takes
`clk`, `n_rst`, `cache_bus` and the memory interface. With
`NUM_MASTERS = 0`, the one `masters` element holds `valid` low; the
[bus-master contract](interfaces.md#bus-master-ports) defines the array.
The generated cluster exports the tiles' coherent ports to that fabric.
`atomic_snoop` reads each [setting](#cache-and-fabric-settings) as
`PRISM_FABRIC_<KEY>` from the generated
`fabric_config.vh`. An inherited component manifest keeps source paths relative
to their parent. [Choose the clean-line source](memory.md#choose-the-clean-line-source)
gives the stage defaults and latency.
Its `capabilities.coherence = ["MSI", "MESI"]` describes the protocols it carries.
Each line-allocating cache chooses a protocol supported by the coherent fabric.
The choices can differ across slots in a tile array.

### Peripheral components and registers

| Key | Required | Meaning |
| --- | --- | --- |
| `register_bytes`, `address_alignment` | Yes | Positive bank extent and base alignment |
| `base_parameter` | No | RTL parameter receiving installed base |
| `interfaces.mmio`, `.software` | Yes | Bus and software interface IDs |
| `entrypoints.peripheral` | Yes | Device sources and top |
| `ports.<signal>.direction`, `.width` | Per port | `input`/`output` and positive bit width |
| `ports.<signal>.idle` | Input | Unconnected value; default 0 |
| `ports.<signal>.asynchronous_input` | No | Receiving device synchronizes this input |
| `interrupt.interface`, `.port`, `.kind` | For IRQ | `prism_level_irq_v1`, output name, `timer`/`external`. A `timer` device routes to the CPU timer input by default; one per SoC |
| `interrupt_controller.interface` | For controller | `prism_level_irq32_v1` |
| `interrupt_controller.sources_port` | For controller | Source-vector input name |
| `interrupt_controller.output_port` | For controller | Aggregate IRQ output name |
| `interrupt_controller.present_parameter` | For controller | Installed-source mask parameter |
| `interrupt_controller.hart_count_parameter` | For controller | RTL parameter receiving the SoC hart count |
| `interrupt_controller.software_port` | For controller | Per-hart software-interrupt output |
| `max_harts` | For controller | Positive implemented hart capacity; supplied controller: 32 |
| `bus_master.interface`, `.port` | For bus master | Master interface ID and RTL `mmio_if.host` port |
| `dma_controller.interface` | For DMA | `prism_dma_request_v1` |
| `dma_controller.requests_port` | For DMA | 32-bit request-vector input |
| `dma_controller.present_parameter` | For DMA | Parameter receiving connected-line mask |
| `dma_requests.<name>.interface` | For request output | `prism_dma_request_v1` |
| `dma_requests.<name>.port` | For request output | RTL request-level output |
| `serial_enable` | No | Gate the device with the assembly's `ENABLE_SERIAL`. Defaults to false. |
| `peripheral_clock.min_hz`, `.max_hz` | No | Inclusive peripheral clock limits in Hz. Equal bounds require a fixed rate. |
| `spi_timing.clock_port`, `.return_port` | For board SPI | Component ports for forwarded SCK and dedicated return data |
| `spi_timing.bidirectional_input`, `.bidirectional_output`, `.bidirectional_enable` | For board QSPI | Port names for the bidirectional return data group |
| `exemptions.ineligible_regions` | For exemption rules | Map regions that cannot be preserved |
| `exemptions.reservation_bytes`, `.prefix_words` | For exemption rules | Byte limit for the region and number of 32-bit words before the array |
| `reset_source.interface` | For reset sources | `prism_soc_reset_v2` |
| `reset_source.request_port` | For reset sources | One-bit output in `ports`; holds a reset request until acknowledgment |
| `reset_source.board_reset_port` | For reset sources | Active-low input for state that survives watchdog reset |
| `reset_source.acknowledge_port` | For reset sources | Sequencer acknowledgment input |
| `reset_source.exempt_port` | For reset sources | Packed EXEMPT word array output |
| `reset_source.exempt_words_parameter`, `.exempt_mask_parameter` | For reset sources | Word count and installed-bit mask parameter names |
| `[[registers]]` | For software layout | Ordered register array |
| `registers.name`, `.offset`, `.access` | Per register | Lowercase name, byte offset, `ro`/`rw`/`wo` |
| `registers.fields.<field>.lsb`, `.width` | Per field | Nonoverlapping bits inside the 32-bit word |
| `registers.count` | For arrays | Positive word count, or `"exempt_words"` from the map; C exports an array |

Exemption validation uses the installed reset source's rules. A map used
without an installed reset source takes exemption rules from the register descriptions
it references.

Registers use four-byte-aligned, nonoverlapping, ascending offsets within `register_bytes`.
A component with registers sets a lowercase-identifier `name` and `interfaces.software`.
Names use lowercase C identifiers and avoid C/C++ keywords. Fields use masks and shifts.
Use `rw` for readable write-one-to-clear registers; describe their side effects in the device guide.
Use an unreserved SystemVerilog identifier for each port and parameter. Bind
each port once, including the register interface `bus`. Two input ports can
connect to the same logical signal. Assign each parameter once.
`[bus_master]` describes a separate host port, while `interfaces.mmio` describes
the register device port. `[dma_controller]` receives all routed request levels;
bit n of its present mask marks connected request n. `[dma_requests.<name>]`
describes one internal request output, such as UART `tx` at RTL port `tx_request`.
These outputs use SoC `dma_requests` bindings rather than SoC `connections` and board pins.
Their timing obligations are in [DMA request lines](interfaces.md#dma-request-lines).

### Assembly, storage and buses

| Key | Required | Meaning |
| --- | --- | --- |
| `interfaces.memory` | Storage/system bus | Assembly slot's memory interface |
| `interfaces.bus`, `.devices` | Peripheral bus | Upstream and device bus interfaces |
| `entrypoints.component`, `.bus` | By slot | Sources and top |
| `max_harts` | Assembly | Maximum tile count without a tile array |
| `synthesis_component` | Assembly | Manifest-relative component with the `tile`, `cpu` and `soc` synthesis entry points |
| `tile_array.supported` | For tile arrays | `true`: `cpu` and `soc` accept a generated cluster |
| `tile_array.cache_boundary` | For tile arrays | `false`; the registered-cache audit skips clusters |
| `tile_clock_crossing.interfaces` | For tile clocks | Fabric interface IDs the [tile clock crossing](interfaces.md#tile-clock-crossing) carries |
| `interfaces.fabric`, `.report` | Assembly | Fabric and report interfaces |
| `interfaces.application_restart` | For restart | `prism_rv32_rom_restart_v2` |
| `entrypoints.soc.top` | Assembly | Module instantiated for each SoC by a system build |
| `entrypoints.cpu.components`, `.soc.components` | Assembly | `["tile", "fabric"]` |
| `component_slots.<role>.entrypoint` | Per slot | Selected component's entry name |
| `component_slots.<role>.interface_key`, `.interface` | Per slot | Required interface key and accepted ID or array of IDs |
| `component_slots.<role>.define` | Per slot | Macro naming the RTL module to instantiate |
| `capabilities.storage_primitive` | No | Vivado reference-name glob required under this storage instance by the board netlist audit |
| `component_slots.<role>.instance` | With a storage primitive check | RTL instance name inside the SoC assembly |
| `component_slots.<role>.region` | No | Descriptive `ram` or `rom` label; capacity comes from the map |

Peripheral component ports and SoC `connections` supply the top-level port list;
follow [integration](integration.md#4-expose-the-output). Storage capacity comes from the map.

### Platforms

| Key | Required | Meaning |
| --- | --- | --- |
| `name` | No | Descriptive platform name; the system manifest's `board.platform` selects the platform by its directory name |
| `part` | Yes | FPGA device identifier |
| `family` | For Quartus | FPGA device family name (for example, `"Agilex 3"`) |
| `architecture` | For a design with memory primitives | [Architecture manifest](#architecture-manifests) whose files build the design's memories on `part` |
| `toolchain` | No | Default `TOOLCHAIN` for this platform; defaults to `"vivado"` |
| `programmer` | No | Default `PROGRAMMER` for this platform; defaults to `"vivado"` |
| `openfpgaloader_cable` | No | The board's programming cable for `PROGRAMMER=openfpgaloader`, as [openFPGALoader names it](https://trabucayre.github.io/openFPGALoader/compatibility/cable.html); openFPGALoader chooses when omitted |
| `extends` | No | Parent platform manifest |
| `system_clock.input_port`, `.reset_port` | Yes | Oscillator input and reset port names |
| `system_clock.reset_active` | No | Reset button level that holds the system in reset: `"low"` (default) or `"high"` |
| `system_clock.input_hz`, `.vco_hz` | Yes | Reference frequency and selected VCO frequency (Vivado) or rate-grid base `vco_hz / N` (Quartus), in Hz |
| `system_clock.vco_range_hz` | Vivado platforms | Inclusive VCO frequency limits in Hz |
| `system_clock.input_divider` | Vivado platforms | Reference divider before the feedback multiplier |
| `system_clock.feedback_multiplier_range`, `.feedback_multiplier_step` | Vivado platforms | Inclusive feedback bounds and the supported increment |
| `system_clock.max_generated_domains` | Yes | Maximum domains consuming clock generator outputs |
| `system_clock.min_divider`, `.max_divider` | Yes | Inclusive integer output-divider limits |
| `system_clock.primitive`, `.buffer` | Yes (`.buffer` on Vivado platforms) | RTL module or IP component names for the clock manager and clock-buffer interfaces. Quartus platforms require `"altera_iopll"` |
| `system_clock.reset_release` | No (Quartus platforms) | Optional Reset Release IP component name (for example, `"altera_s10_user_rst_clkgate"`) |
| `system_clock.output_count`, `.inverted_output_count` | Yes (`.inverted_output_count` on Vivado platforms) | Counts of regular and inverted primitive output ports |
| `system_clock.uncertainty_ns` | Yes | Nonnegative clock margin in nanoseconds. With external RAM it applies to the oscillator, system domains and forwarded SPI clocks. The controller supplies its internal PHY constraints. |
| `system_clock.constraints` | Yes | Clock/reset constraint fragments (`.xdc` or `.qsf`) beside a platform manifest of the chain |
| `pin_buffers.bidirectional`, `.output` | For open-drain or forwarded clocks on Vivado | RTL pad buffer module names matching the IOBUF and OBUF port contracts |
| `configuration_properties.<name>` | No | Device or design configuration assignment value as a string (Vivado `set_property` or Quartus `set_global_assignment`) |
| `resources.<name>.port`, `.width` | Per resource | Physical port name and positive width |
| `resources.<name>.directions` | Per resource | Nonempty subset of `input`, `output`, `enable`; `enable` needs both others |
| `resources.<name>.constraints` | Per resource | Pin constraint fragments (`.xdc` or `.qsf`) beside a platform manifest of the chain |
| `resources.<name>.adapter` | Analog resource | ADC adapter component with `interfaces.sample = "prism_adc_sample_v1"` |

[Port to another board](fpga.md#5-port-to-another-board) describes the clock topology these values select.
An ADC adapter lists one input name per physical resource bit in
`adapter_pins.pad_ports`, and may list unused one-bit inputs held low in
`adapter_pins.grounded_ports`. Use `peripheral_clock` to declare its rate limits.
A platform that `extends` another inherits its part, clock and resources; each constraint
and adapter path stays relative to the manifest that declares it.
A platform manifest also takes the shared `examples` and `[[test_runners]]` keys;
`make sim` on the platform manifest checks them.

### Architecture manifests

An architecture manifest chooses how one FPGA architecture builds each [memory primitive](glossary.md).
A platform selects it with `architecture`. It lists every memory itself and does not take `extends`.

| Key | Required | Meaning |
| --- | --- | --- |
| `name` | No | Descriptive architecture name |
| `dependencies` | For `make sim` | Component manifests of the primitives that the table lists |
| `memory_primitives.<module>` | Per primitive | Source file, relative to the manifest, that defines the module with the primitive's ports and parameters; `"portable"` keeps the primitive's own file |
| `[[test_runners]]` | No | Runners for `make sim` on the manifest |

Every FPGA build and `make check` of a system with a board stop when the design uses a primitive that the
table leaves out, or uses any primitive on a platform that names no architecture. [Add an FPGA architecture's
memories](memory.md#add-an-fpga-architectures-memories) gives the steps.

### Memory controllers

A memory controller component connects a SoC's external RAM port to board pads.
Your system manifest selects it with [`board.memory`](#system).

| Key | Required | Meaning |
| --- | --- | --- |
| `part`, `interfaces.memory` | Yes | FPGA part and external memory interface ID |
| `entrypoints.adapter` | Yes | Controller wrapper top and compilation units |
| `memory_controller.input_hz`, `.user_hz` | Yes | Platform oscillator and controller output rates |
| `memory_controller.capacity_bytes` | Yes | Maximum installed size allowed by this controller |
| `memory_controller.constraints` | Unless `generate_ip` | Component-relative XDC fragments |
| `memory_controller.init_files` | No | Controller memory files used at synthesis, including calibration firmware |
| `memory_controller.generate_ip`, `.ip_inputs` | No | Synthesis Tcl and its input files |
| `memory_controller.exclusive_primitives` | No | Hard blocks the controller reserves against another board adapter |
| `pads.<port>.direction`, `.width` | Yes | Physical port direction and positive bit width |

The `generate_ip` script runs in the board project before RTL synthesis;
`$output` names the board build directory.

### Runtime, boot service and UART bridge

| Key | Required | Meaning |
| --- | --- | --- |
| Runtime `name`, `linker` | Yes | Runtime name and linker script |
| Runtime `stack_bytes` | Yes | Per-hart bytes; multiple of 16, at least 512; all stacks together are smaller than installed RAM |
| Runtime `required_native_extensions` | Yes | Required instruction behavior |
| Runtime `emulated_extensions` | No | Empty list |
| Runtime `sources`, `headers` | No | Lists of runtime-relative paths. Each file needs a distinct name that the SDK leaves free |
| Runtime `application_abi` | Yes | `prism_ram_app_v4` |
| Boot service `name`, `transport` | Yes | Name; `prism_uart_loader_v3` transport |
| Boot service `startup`, `source`, `linker`, `runtime` | Yes | Service-relative files |
| Boot service `sources`, `headers` | No | Additional service-relative files |
| Boot service `required_native_extensions` | Yes | Required CPU extensions |
| Boot service `required_execution_contract` | Yes | Required RAM-loading behavior |
| Boot service `required_interfaces.uart_registers` | Yes | Software interface ID required from the installed UART and exposed by the resolved assembly |
| Boot service `required_interfaces.<name>` | As needed | Other required interface IDs from the assembly's `interfaces` |
| Boot service `uart.region`, `.register_bytes` | Yes | Memory-map region and minimum register bank size |
| Boot service `uart.rx`, `.tx` | Yes | One-bit receive and transmit ports on the selected UART component |
| Boot service `application_abi` | Yes | `prism_ram_app_v4` |
| Bridge `interfaces.transport` | Yes | `prism_uart_bridge_v1` |
| Bridge `interfaces.reset` | No | Descriptive restart interface ID |
| Bridge `entrypoints.bridge` | Yes | Sources and top matching the bridge transport ports |
| Bridge `peripheral_clock.min_hz`, `.max_hz` | For a fixed RTL rate | Clock limits for the bridge's divider and baud |
| Bridge `protocol.version`, `.baud` | Yes | Integers 1 and 115200 |
| Bridge `protocol.max_targets`, `.max_payload` | Yes | Integers 32 and 64 |

Runtime sources and headers have unique basenames other than `ram_start.S`,
`linker.ld`, `riscv.h`, `unchecked.h`, `prism_memory_map.h`,
`prism_irq_handlers.h` and `prism_irq_dispatch.c`.
Install the UART register bank at the base of the region the boot service names.
The resolved assembly exposes the installed UART's register interface unless its
manifest declares that interface explicitly. An explicit declaration must match
the boot service's requirement.
[Runtime requirements](firmware.md#runtime-requirements) describe startup, and
[UART upload](uart_upload.md) defines images and transport.

### Bench

A bench description names a bench and its elaboration values; a case table beside
the bench lists its [cases](glossary.md).

| Key | Required | Meaning |
| --- | --- | --- |
| `name` | No | Descriptive label; runs are named by `top` |
| `source` | Yes | SV bench path |
| `top` | No | Module name; defaults to filename stem |
| `parameters.<name>` | No | Integer or SV-literal string elaboration value |
| `memory_latency` | No | Positive runtime wait when `runner.accepts_latency` is true |
| `case` | No | Case that `BENCH` runs from this description; without it, every applicable case runs |
| `cases` | No | Array of cases that the suite runs |
| `include` | No | Case file path, or list of paths, whose `[[cases]]` follow this file's cases |

Each `parameters` key must name an overridable parameter of the bench `top`, not a
`localparam` or a parameter of another module. `lint` and `sim` reject any other name
before simulation, with either simulator. The SoC supplies `EXTENSIONS` and hart count.
Paths are relative to the bench description. An adjacent `<bench>.toml` case
table supplies the unit bench's trials in the suite.
The suite and `BENCH` run every applicable case; `CASE` runs one by name.
Conditions filter the built SoC; they preserve its hardware configuration.
An alternate bench description inherits `runner` keys from the file beside
its source. Overrides apply by key, and helper paths stay relative to the
file that supplies them.

| `runner` key | Meaning |
| --- | --- |
| `program` | `"assembly"` or `"c"` for a bench with the RAM-image `PROGRAM` parameter |
| `default_assembly` | Selects this bench for assembly `PROGRAM` without `BENCH`. Declare it on one bench in the tile's core suite. |
| `accepts_latency` | Accepts `+LATENCY`. Defaults to a wait of 2. |
| `finish_on_wfi` | Supplies `+FINISH_ON_WFI` for direct runs and Spike comparisons |
| `optimize` | `false` compiles the bench's default run in a core or cache suite with `OPT_FAST=-O0` and `OPT_SLOW=-O1`. The defaults are `-O1` for `OPT_FAST`, the simulation code, and `-O0` for `OPT_SLOW`, the start-up code. Use it for a bench that takes longer to compile than to simulate. |
| `gls_scope` | Netlist boundary of the comparison, one of `core`, `tile` or `soc` |
| `cache_dump` | Supplies the `+CACHE_DUMP` output path for RAM programs |
| `helpers` | Extra simulation source paths relative to this bench manifest |
| `integration_suite` | Includes a description under `testbench/soc/` in the SoC integration suite |
| `external_memory_cases` | `case` selectors that connect the bench's external storage model. On a SoC with external RAM, only these cases run. |
| `report` | Set `required_text`, `line_prefix` and `title` to require a simulator output marker and write matching lines to `REPORT.md` |

An included case file holds only `[[cases]]` entries. Their program `source`
and `memory` paths are relative to that file.

| Case key | Required | Meaning |
| --- | --- | --- |
| `name` | Yes | Unique name starting with an ASCII letter or underscore. Later characters may also be digits or hyphens. |
| `case` | No | Bench's `CASE` string. Defaults to `name`. An empty string leaves a standalone bench's parameter at its RTL default. |
| `parameters.<name>` | No | Overrides the description's elaboration values |
| `plusargs` | No | Runtime strings, with optional leading `+`; defaults to empty |
| `image` | No | Prepared image path or `{<program>.image}` for `--image` |
| `max_cycles` | No | SoC or tile case with a runtime image. Defaults to 5,000,000 cycles. |
| `max_instructions` | No | Spike instruction limit of a program case. Defaults to 2,000,000. |
| `memory_latency` | No | Runtime memory wait for a bench with `runner.accepts_latency`. Overrides the description's value. |
| `timeout` | No | Host seconds per simulator stage for SoC or tile cases (default 900), or for running a standalone model (default 600) |
| `memory` | No | Memory-map TOML for a component bench case |
| `covers` | No | Parts the case checks: `tile`, `fabric`, `coherent`, `fabric_masters`, a `[components]` slot or a bench role. `make sim` with [`COVERS`](build-system.md#simulation-modes) selects the case by tag, and CI reruns it only for a part it has not run with. |
| `covers_interfaces` | No | Software interface IDs whose installed devices the case checks |
| `matrix` | No | Table of axes, each an array of values. Expands into one case per combination (below). |
| `when` | No | Applicability conditions; all must hold |
| `programs` | No | Array of named software inputs |

Case tables pass only their explicit completion plusargs, except in program
cases that compare with Spike (below). Include
`FINISH_ON_WFI` for terminal masked WFI; omit it to exercise resumable WFI.
Use `case` for the CASE parameter.
Both limits take positive integers. With a runtime image, the runner passes the
cycle limit to the bench as `+MAX_CYCLES`. A standalone bench uses `timeout`
as its host limit and must enforce any cycle limit itself.
A standalone component bench's table rejects `when`, `programs` and `image`. Its `memory`
key is relative to the table and replaces the bench's default memory map for that case;
tables run in a SoC or tile context reject `memory`.

| `when` key | Meaning |
| --- | --- |
| `devices` | Every listed bench role binds an installed device |
| `device_interrupts` | Each listed role's device has an interrupt source in the map |
| `distinct_inputs` | At least two bench signals from role `pins` tables, each connected to a different SoC input |
| `exempt` | Each listed role's device has a watchdog EXEMPT bit |
| `peripherals` | Every listed component `name` is installed |
| `regions`, `interrupts`, `ports` | Every listed map region, interrupt source or logical port is installed |
| `dma_requests` | Every listed DMA request line is routed from an installed peripheral |
| `core_capabilities`, `data_cache_capabilities` | Each tile declares every named capability with the specified boolean value on its core or data cache |
| `extensions` | Every tile implements each listed extension, and the case's compiler target includes each listed extension outside the tiles' custom extensions |
| `absent_extensions` | No tile implements a listed native extension |
| `min_harts`, `max_harts` | Inclusive positive hart-count bounds |
| `min_ram_bytes`, `max_ram_bytes` | Inclusive positive RAM-size bounds |
| `coherent` | Boolean; fabric declares a coherent interface |
| `reset_source` | Boolean; a peripheral declares a reset-source contract |
| `boot_service` | Boolean; SoC has a boot service |
| `retirement_stream` | Boolean; every tile supplies retirement records |
| `timer_irq` | Boolean; an installed timer drives the `timer` interrupt |
| `service_irq` | Boolean; a bench role binds an interrupt controller at the map's `irq` region base |
| `tile_clocks` | Boolean; a tile can run on its own clock: the fabric declares `capabilities.paced_line_beats` and the assembly's `tile_clock_crossing.interfaces` lists the fabric's interfaces |

A bench role connects the bench's test host to one installed peripheral. Each
component's `[[bench_roles]]` entries bind devices in the order listed. For each
role, Prism considers the remaining devices that connect the required pins.
The timer wired to the harts' timer interrupt and the UART used by the boot
service take priority for their roles.
Otherwise, Prism prefers the device at the base of the region with the same
name as the role, then the lowest base address.

When several role pins share one SoC input, the bench uses the first bound
signal that the case drives. With no driver it uses the input's idle value.
Set `distinct_inputs = ["gpio_in", "gpio_b_in"]` for a case that drives the
two GPIO banks independently. Use the bench signal names even when you
rename the SoC ports.

The boot service uses the installed interrupt controller's address. Set
`service_irq = true` when the case requires that controller at the base of the
map's `irq` region.

| Program key | Required | Meaning |
| --- | --- | --- |
| `name` | Yes | Unique identifier used in input placeholders |
| `kind` | No | `ram` (default), `image`, `application`, `upload` or `loader` |
| `source` | Except loader | C/assembly file, or application directory |
| `sources` | No | Repository-relative globs; replaces `source` and runs the case once per matching file |
| `exclude` | No | Repository-relative globs removed from `sources` |
| `stress_seeds` | No | 1 to 64; replaces `source` with that many generated stress programs. Requires an assembly program bench |
| `stress_length` | No | Random instructions per stress program, 1 to 2048; defaults to 256 |
| `region` | For image | `rom` or `ram` for a raw assembly image |
| `parameter` | No | Bench parameter receiving the quoted image path |
| `defines` | No | Compiler definitions for raw images, RAM assembly, file-source applications and uploads, and program-case RAM inputs; a directory build takes them in `build` |
| `symbols` | No | ELF symbol names exported to input placeholders |
| `fill_word` | No | Unsigned 32-bit fill for application RAM after the payload; defaults to zero |
| `reference` | No | Compare a program case's RAM input or a C `application` with Spike. Defaults to true for a program case's RAM input. At most one input per case can use `true`. |
| `clock_hz`, `peripheral_hz` | No | Boot service clocks; each defaults to 100000000 |
| `baud`, `timeout_ms` | No | Boot service timing; defaults to 115200 and 1000 |
| `build`, `elf` | For directory | Build argument array and resulting ELF path, relative to the directory |

`ram` compiles C with the benchmark startup, or assembly with its own `_start`
at the RAM base, and supplies `--image`. `image` assembles a raw region image.
`application` and `upload` build the boot service's application ABI and export both
RAM words and upload bytes; the bench performs restart or serial transmission.
`loader` builds the boot service. Use `parameter` or `image` to connect an
application or boot service input to the bench.

For a Spike comparison, the bench and Spike must start from the same RAM
image. For a C application named `app`, set `image = "{app.image}"`.
The comparison includes `fill_word` in RAM after the application payload.

Parameters, plusargs, `image`, compiler definitions and directory build arguments
accept `{root}`, `{soc}`, `{output}` and generated memory values such as `{ram_base}`.
For each bound bench role they also accept:

| Placeholder | Value |
| --- | --- |
| `{role.name}` | Device name, such as `dma`; `{role.name}_irq_handler` names the device's generated handler |
| `{role.base}` | Base address |
| `{role.exempt}` | EXEMPT bit number |
| `{role.irq_bit}` | Interrupt source number |
| `{role.irq_mask}` | One bit at the interrupt source |
| `{role.irq_claim_id}` | Value the claim register returns for the source: the source number plus 1 |
| `{role.request.<output>}` | DMA request number of a request output, such as `{uart.request.tx}` |

The three interrupt placeholders are 0 when the role's device has no routed interrupt.
A program that uses `{role.request.<output>}` in `defines` or `build` requires
that output to be routed on the device bound to the role. Use `when.dma_requests`
to require specific line names in the memory map.
Each named input exports `{name.image}`. Applications
also export `{name.elf}`, `{name.payload}`, `{name.bytes}` and `{name.crc}`;
the payload contains one hex byte per line and CRC is eight hex digits.
Definitions and build arguments see only the inputs listed before theirs.
For directory builds, `{source}` is the application directory and `{output}`
is that input's build directory. The build runs with its explicit argv
in the source directory; `elf` accepts the same placeholders.
`symbols` preserves the input ELF and exports each requested
symbol as `{name.symbol.label}` in decimal and `{name.hex.label}` in hexadecimal.
A missing symbol fails input preparation.

A program case runs a `ram` input on a bench that writes retirement records:
a bench with `runner.program = "assembly"`, or a `system_tb` case with
`case = "program"`, which takes RAM-linked C or assembly. Each assembly program
starts at the RAM base. The runner includes `prism_memory_map.h` so the source can
use `PRISM_RAM_BASE` and `PRISM_RAM_BYTES`. The input compares with Spike unless it
sets `reference = false`; use that for a program whose environment prevents
comparison, and record the reason. The runner supplies `FINISH_ON_WFI`, `IMAGE`,
`TRACE`, `DUMP`, `MAX_CYCLES`, `LATENCY`, `CACHE_DUMP`, `EXPECTED` and
`EXPECTED_MASK` to a compared case, so its `plusargs` must not name them.
An `application` input with `reference = true` boots Spike and the bench from the
boot service ROM when every tile publishes retirement records and your SoC
manifest selects a boot service. Elsewhere its case runs without Spike, and the
runner supplies `FINISH_ON_WFI` when the bench's runner sets `finish_on_wfi`.
[How the Spike comparison works](verification.md#how-the-spike-comparison-works) describes the comparison.

A case with `sources` or `stress_seeds` expands into one case per program,
named `<case>/<source stem>` or `<case>/seed<NN>`. One input per case
can expand. Each pattern must match a file, and the stems must be unique. The
expanded cases keep the base case's `case` value.

A case with `matrix` expands into one case per combination of its axis values.
The first axis changes slowest, and each combination then expands its own
`sources` or `stress_seeds`. This entry gives `run_lat2_seed1`,
`run_lat2_seed17`, `run_lat7_seed1` and `run_lat7_seed17`, in that order:

```toml
[[cases]]
name = "run_lat<lat>_seed<seed>"
matrix = { lat = [2, 7], seed = [1, 17] }
plusargs = ["IRQ_SEED=<seed>"]
[cases.parameters]
RAM_LAT = "<lat>"
```

`<axis>` in a value, but not in a key, stands for the axis value. A string that
is only a placeholder becomes the value with its type, so `RAM_LAT` is the
integer 2 or 7. Inside a longer string the value is text: a boolean is `true` or
`false`, and an array or table uses Python syntax. Placeholders fill values
inside `parameters`, `when` and `programs`, but can't replace those whole
tables. For fields that change together, list tables:
`cpu = [{ mhz = 25, hz = 25000000 }, { mhz = 50, hz = 50000000 }]` supplies
`<cpu.mhz>` and `<cpu.hz>`. Use every axis and table field, match every
placeholder to exactly one of them, and make the expanded names unique. In a
record with a `matrix`, any `<name>` made only of letters, digits, `_`, `-` and
`.` is a placeholder, and there is no escape. Other `<...>` text stays as
written. Runtime placeholders such as `{ram_base}` are filled later, so one
string can hold both kinds. `CASE` and a description's `case` key take an
expanded name.

[Change a case](verification.md#change-a-case) shows complete bench files.

## Trap constants

| Key | Required | Meaning |
| --- | --- | --- |
| `exceptions.<CAUSE>` | Yes | RV32 exception code |
| `access_faults.<CAUSE>` | Yes | RV32 access-fault code |
| `interrupts.<CAUSE>` | Yes | IRQ code combined with the interrupt bit |

`source/contracts/trap_causes.toml` holds the codes, each below `0x80000000`.
`python3 scripts/build/trap_defs.py` generates `firmware/include/trap_causes.h` and
`source/contracts/packages/trap_causes_pkg.vh` from it; `--check` reports a stale copy.
