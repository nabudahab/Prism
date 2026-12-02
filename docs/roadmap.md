# Status and roadmap

This page lists work in progress, planned work and known issues. The
[core guide](cores.md), [configuration guide](configuration.md) and
[verification guide](verification.md) describe what Prism supports today.

## Status

| Area | Status | Evidence |
| --- | --- | --- |
| Base | Partial | [Base's core manifest](../source/core_tiles/base/core.toml) lists two limitations: a failed queued-store refill reports through MWBERR and interrupt 16 instead of a precise store access fault; other requesters' writes to uncached addresses leave an LR reservation in place |

## Command and manifest status

This table lists commands and manifest keys that work only in part.

| Interface | Status | Code behavior or required work |
| --- | --- | --- |
| `benchmark`, `gls` on a tile array | Partial | Both need one tile on a scalar (non-tile-array) fabric, such as the direct fabric of `configs/base.toml`, and reject a SoC on `atomic_snoop` even with one tile; `synth` and `route` take only `BOUNDARY=cpu` or `soc` there |

## Planned development

| Workstream | Planned capability | Starting point and decisions |
| --- | --- | --- |
| Multi-tile SoC | Per-[hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts) reset and timer/external interrupt targeting | Tiles share one reset and timer/external interrupt levels. Define independent hart lifecycle and interrupt targeting while preserving outstanding transactions and dirty cache lines. |
| Tile clock domains | Independent tile clocks within a SoC | The tiles, fabric, RAM and ROM share one clock; peripherals may use another. Define clock crossings for requests, completions, snoops and interrupts, manifest clock assignments and reset sequencing. Preserve ownership, ordering and forward progress across clock ratios. |
| Heterogeneous coherent tiles | Base, Singlecycle and Hazard3 tiles sharing coherent memory with independent tile clocks | Tile arrays support different cache configurations but require the same core and ISA. Extend source isolation to different cores and vendor RTL, define compatible coherence and reservation handling, and choose a common firmware ISA/ABI baseline with rules for specialized per-hart code or selected instruction emulation. Verify mixed-core execution across clock ratios. |
| Hazard3 AHB5 crossbar | Hazard3's AHB5 ports connected through an AHB5 crossbar | Each of Hazard3's two AHB5 ports reaches the fabric through an adapter and that channel's selected cache or uncached transport. Define the crossbar's managers, subordinates, arbitration, error responses and exclusive transfers, and how caches and fences connect to it. |
| Multi-hart Hazard3 | Several Hazard3 harts with shared memory and atomics | Tile arrays give each slot its own module names and reject cores with `[vendor]` sources. Define slot isolation that leaves upstream sources unmodified. Add an exclusive monitor that follows writes from other harts and DMA. Define forward progress for AMOs that retry, and reservations with private caches that can write a line they hold without a bus transaction. |
| Cache geometry | Manifest-configurable associativity and cache-line (block) size for instruction and data caches | [Set counts are configurable](configuration.md#change-caches); the instruction cache is direct-mapped with eight-byte lines, and both data caches use two ways and sixteen-byte lines. Define supported geometries in each cache component's `[microarchitecture]` settings. Generalize lookup, replacement, refill and dirty-line maintenance; define compatible line sizes, beat counts and alignment for coherent caches and fabrics. Verify each supported geometry. |
| Additional coherent cache participants | More coherent cache implementations and broader memory-ordering coverage | Extend the coherent sidebands beyond the probed data cache and uncached transport. Extend two- to four-hart RVWMO tests with additional participants, configurations and programs. |
| Non-blocking FENCE | Ordering markers that allow later independent accesses to proceed | Base holds MEM during cache maintenance. Define marker completion, preserve FENCE.I and ensure visibility to non-coherent agents. |
| Split-transaction coherent bus | Multiple outstanding snooping transactions | The atomic fabric completes each transaction before granting another. Define tags, response ordering, concurrent requests for one line, snoop-response collection and compatibility with the cache interfaces. |
| Directory-based coherence | Point-to-point coherence requests and invalidations guided by a sharer directory | Define directory location and sharer representation, ownership, messages, acknowledgments and transient states for compatible caches and fabrics. |
| Peripheral bus | An alternative peripheral interconnect, with AHB or APB under consideration | Select a protocol and peripheral adapters to supplement the MMIO interconnect. Hazard3's CPU-side AHB adapter serves a separate connection. |
| Performance instrumentation | Detailed stall attribution, bottleneck visualization and application profiling | The [benchmark flow](verification.md#measure-a-benchmark) reports cycles, instructions and IPC, and stall and redirect counts for tiles whose manifests declare the probe defines. Base's [counter profile](../testbench/soc/system_tb_program.svh) also counts data stalls, loads, stores, cache misses (with a data cache that declares its miss probe) and accepted fabric read and write beats. Extend it to dependencies, execution-unit waits, store queues, fabric/MMIO waits, fences and control-flow recovery; distinguish immediate and downstream causes. Add optional cycle traces. Count overlapping causes and report unknown causes. Export workload, configuration and measurement boundaries; graph cycles and percentages by cause and compare runs. Validate with directed simulation workloads before selecting FPGA counters and evaluating their cost. |
| Prism SDK drivers and runtime services | Peripheral driver APIs, runtime services and maintained releases | [SDK generation](firmware.md#5-refresh-the-sdk) supplies hardware-derived bindings, runtime and application projects; the [packager](../scripts/package_platformio.py) produces versioned archives and a firmware starter. Define driver APIs, interrupt and blocking behavior, API documentation, examples and release compatibility checks. Coordinate runtime services with standard I/O and allocation. |
| DMA expansion | SPI, I2C and ADC requests; repeat/ring transfers; direct-fabric master access | [DMA](dma.md) supports counted transfers and UART TX/RX requests on a snooping fabric. Add other request sources and repeat/ring programming. Add a direct-fabric master port. Define cache maintenance for private caches: clean modified lines before a DMA read and discard cached lines a DMA write overwrites. |
| C standard I/O and allocation | UART-backed stdio and a bounded application heap | Add `_read`/`_write`, buffering, line editing and `malloc` support. Define interrupt-safe UART queues, blocking behavior and SDK linking for applications that build with `-nostdlib`. |
| Hardware debugging and GDB support | Halt, resume, single-step, breakpoints and register/memory access on a running board | Integrate a RISC-V Debug Module, JTAG transport (Pmod or BSCANE2) and [OpenOCD](https://openocd.org/pages/documentation.html) configuration. Hazard3's debug inputs are tied inactive; Base and Singlecycle need debug mode, `dcsr`, `dpc` and trigger CSRs. Define debugger access visibility, per-hart control and peripheral behavior while halted. |
| Memory-mapped hardware accelerators | MMIO commands and coherent bulk-data access | Design pending: the memory map reserves command/control regions and interrupt identities. Define the accelerator hardware and register contract using the [accelerator concept](#memory-mapped-hardware-accelerators-wip). |
| New in-order core | Parallel datapaths and distinct execution units with ordered retirement | Specify issue, completion and retirement behavior, using gem5 MinorCPU as a reference design. |
| FPGA platforms | Additional development boards and FPGA families, including toolchains beyond Vivado | Extend the [platform flow](fpga.md) beyond Nexys Video. The next board is the RealDigital Urbana (Spartan-7 XC7S50). Add board pin and timing constraints, clock and reset adapters and toolchain integration; verify each board with the boot service and an uploaded application. |
| DDR/MiG integration | External DDR memory through the Memory Interface Generator (MiG) | Add a memory adapter and board-level DDR integration. Define controller interface, address mapping, clock/reset crossings, calibration readiness and verification. |
| Additional ISA/compiler integrations | Architectures beyond the supplied RV32 profiles | Extend the hardware contracts, compiler targets, runtime and verification to match each additional architecture. |
| Reusable transaction-level verification | Shared stimulus, monitors and scoreboards for subsystem transactions | The [atomic snooping bus bench](../source/memory_fabrics/atomic_snoop/tb/atomic_snoop_bus_tb_environments.svh) includes transaction scoring and randomized stimulus. Define reusable checks against public interface contracts and extend coverage across compatible implementations. |
| Multi-hart Spike comparison | Compare each hart's retirement records with Spike for programs that share memory | Multi-hart comparison checks final RAM. Extend the reference adapter to step harts in RTL retirement order and check load and SC results against store visibility, which can follow retirement. Compare final RAM for synchronized conflicting accesses and check racy litmus outcomes against the memory model. |
| Reusable firmware-driven system verification | Reusable scenarios and coverage across SoC and system configurations | [Application simulation](firmware.md#2-simulate-an-application) and the SoC suite exercise boot, interrupts, WFI, DMA and shared memory. Define reusable scenario stimulus, outcome checks and observability across composed SoCs. |

<a id="memory-mapped-hardware-accelerators-wip"></a>

## Memory-mapped hardware accelerators · WIP

The proposed software model issues commands through memory-mapped I/O (MMIO).
Bulk data moves between RAM and the accelerator. The intended integration
instantiates the accelerator as a memory-system participant that
performs dedicated work issued through MMIO commands. A
[snooped master port](interfaces.md#bus-master-ports) provides coherent beats
without holding cache lines. An accelerator with a cache needs the
[coherent bus contract](interfaces.md#coherent-bus) used by cores.

The [memory map](memory.md#memory-map-rules) reserves four 4-KiB
command/control regions, `accelerator_0` through `accelerator_3`, each marked
`WIP`. A region reserves address space; component choice and a command/register
contract define its implementation. Bulk-data storage belongs in RAM rather than
these command/control regions.

The map also reserves one external-controller source per slot, with bits 16–19,
masks `1 << bit` and claim/completion IDs 17–20. These reserve an aggregated
completion/error notification path: device-local cause/status can distinguish
the reasons. Installed, routed devices drive IRQ levels and contribute
controller PRESENT bits. Source bits are separate from RISC-V machine causes; see the [controller contract](peripherals.md#interrupt-controller).

The [`cache_fabric_if`](../source/contracts/interfaces/cache_fabric_if.vh)
carries blocking instruction/data beats. A cache-holding accelerator also needs
`coherent_bus_if` on the atomic snooping fabric, including peer lookup responses,
line ownership and shared reset. A master that holds no line uses `mmio_if` and
the fabric snoops on its behalf. Accelerator hardware and its register contract remain design work.

| Design choice | Work to settle |
| --- | --- |
| Commands and results | Register layout, command acceptance, completion reporting, errors and software ordering |
| Completion/error interrupts | Event definitions and retention, device-local cause/status and masks, acknowledgment and reassertion, reset/cancel behavior, and ordering of result/RAM visibility before IRQ assertion; controller completion releases the claim, while device acknowledgment clears its cause |
| RAM bulk-data movement | Transfer ownership, addressing, access permissions and the relationship to DMA |
| Coherent participation | Participant identity, supported coherence protocol, cache-line ownership and ordering with core accesses |
| Composition and lifecycle | Component/interface descriptions, arbitration, clocks, reset and in-flight work handling |
| Verification | Command-side effects, RAM visibility, coherence interactions, errors and forward progress |

<a id="data-cache-coherence"></a>

## Data-cache coherence

[Caches and visibility](memory.md#caches-and-visibility) describes the coherence
protocol that `probed_data` and `atomic_snoop` implement.
The [planned development](#planned-development) table covers changes to FENCE,
hart lifecycle, additional cache participants and memory-ordering checks.
The [RVWMO litmus suite](verification.md#rvwmo-litmus-suite) exercises two to
four harts.

## Possible future experiments

Ideas to explore later. None has a design or a commitment yet.

| Experiment | Idea | Prerequisites |
| --- | --- | --- |
| Write-back error isolation | Verify that memory errors preserve privilege boundaries, report only authorized information and preserve correct architectural state. | A core with both privilege separation and write-back error reporting; a controlled memory-error model. |

## Known issues

| Area | Issue | File reference / evidence |
| --- | --- | --- |
| Bench coverage | The coverage inventory matches each elaborated module's name against the bench sources the suite reaches, and each installed part against the `covers` tags (or, for devices, `covers_interfaces`) of applicable cases. It reports 9 warnings on `configs/duo.toml` and 5 on `configs/base.toml`. Both warn for `alu`, `imm_gen`, `dcache_word_bank`, `cpu` and `synthesis_top`, which the enclosing `datapath_tb`, `dcache_tb` and `system_tb` benches instantiate; `synthesis_top_tb` exists as the gate-level fixture, outside the suite's reachable benches. Duo adds the generated tile cluster and its two slot ports, which the SoC cases instantiate, and no case that applies to Duo lists `system_bus` in its `covers` tags. Singlecycle's `branch_control` and the `live_data` cache have no dedicated bench. | [Coverage inventory](verification.md#read-the-summary), [inventory script](../scripts/build/test_inventory.py) |
| Singlecycle AMOs with DMA | An AMO issues its read and write as separate accesses and takes the line lock for neither, so a DMA access can fall between them. LR/SC takes the lock. Lock each AMO from before its read until its write reaches the line. | [Singlecycle core manifest](../source/core_tiles/singlecycle/core.toml) limitations, [Singlecycle datapath](../source/core_tiles/singlecycle/rtl/datapath.sv), [atomic access rules](cores.md#how-singlecycle-executes-atomics) |
| Base timing GLS | The stock Vivado 2025.2 CARRY4 timing model can retain an incorrect output after its inputs settle. The standalone test reproduces this vendor-model failure without Prism. Base has been validated on FPGA hardware. Prism uses the stock timing models. | [CARRY4 reproducer](../verification/gate_level/carry4_reproducer/carry4_tb.sv), run with `sh verification/gate_level/carry4_reproducer/run.sh`; [netlist modes](verification.md#choose-a-netlist-mode) |
| Base retirement reporting | An isolated reporter input sequence that removes an SC from EX/MEM without WB advance or trap entry makes the next retiring instruction report the SC's saved memory metadata. No integrated failure is established: in the Base datapath a valid EX/MEM occupant leaves only on WB advance or trap entry, and both clear that metadata. A pipeline change that discards EX/MEM another way also needs to clear it. | [Base retirement reporter](../source/core_tiles/base/rtl/observation/datapath_reporter.sv), [retirement record](../source/contracts/packages/datapath_report_pkg.vh) |
| I-cache bench geometry | `icache_tb` stops at time 0 with `I-cache fixture supports 2..4096 eight-byte lines` when `IIDX_W` is above 12, although the instruction-cache manifest accepts 1–28. Derive its fixture from the geometry or print `SKIP` for the cases that cannot run. | [I-cache bench](../source/caches/instruction/tb/icache_tb.sv), [cache geometry](configuration.md#change-caches) |
| Hazard3 CSR reads | Outside Debug Mode, the pinned Hazard3 v1.1.1 does not return the old value when one instruction both reads and writes an implemented PMP CSR (`pmpaddr0`–`pmpaddr15`, `pmpcfg0`–`pmpcfg3`), `tdata1`, `tdata2` or `tcontrol`. The CSR write still happens, subject to the CSR's write rules. `csr_swap` and `csr_read_clear` are affected on these CSRs; read-only and write-only instructions are not. Use `csr_read`, then `csr_write`, `csr_set` or `csr_clear`. This is not one atomic step, so prevent other code on the hart from changing the CSR in between. | [Upstream report](https://github.com/Wren6991/Hazard3/issues/62), [CSR helpers](../firmware/include/riscv.h) |
| Hazard3 overlapping instructions | Prism's Hazard3 tile enables the CPU's branch predictor. With the pinned Hazard3 v1.1.1, overlapping instructions, where the same bytes run as part of instructions that start at different addresses, can make the hart livelock without writing the instruction's destination register, or continue at the wrong address. Do not execute overlapping instructions on a Hazard3 hart. The upstream report does not establish that only overlapping instructions cause these failures. | [Upstream report](https://github.com/Wren6991/Hazard3/issues/55), [Hazard3 profile](../source/core_tiles/hazard3/rtl/packages/core_uarch_pkg.vh) |
| Suite SKIP count | A bench's own `SKIP:` lines stay in its `test.log`; the component and SoC suites count only `SKIP ` lines that runners print, so `Summary: N skipped` leaves them out. `dcache_tb`'s final `PASS` line lists its skipped cases. | [Component runner](../scripts/build/component_tests.py), [suite output](../scripts/workflow.py) |
| Tile and SoC cycle limits | Base `core_tile_tb` directed cases other than `wfi_cache` keep fixed cycle limits; program cases use `max_cycles` or `MAX_CYCLES`. Neither grows with the data-cache set count, and a clean or halt needs at least one cycle per set, so a larger `DIDX_W` can exceed them. | [Base tile bench](../source/core_tiles/base/tb/pipeline/core_tile_tb.sv), [cache geometry](configuration.md#change-caches) |
| GLS SoC observation | The SoC gate-level bench traces `halted`, the debug-port RAM word and the outputs named `uart_tx`, `spi_mosi`, `spi_sck` and `spi_cs_n`. GLS does not compare other SoC outputs directly; a difference behind them shows only through a traced signal or final RAM. Derive the observed outputs from the SoC manifest. | [What GLS compares](verification.md#what-gls-compares) |
| MMIO crossing bound | `scripts/vivado/mmio_cdc.tcl` constrains MMIO bundles with a fixed 8-ns maximum delay, valid while CPU and peripheral clocks run at 125 MHz or less. A platform or `target_clock_mhz` above 125 MHz needs a bound derived from its clocks. | [MMIO crossing constraint](../scripts/vivado/mmio_cdc.tcl), [board port](fpga.md#5-port-to-another-board) |
| ROM restart overlay timing | The restart overlay selects its jump on the edge after a ROM request appears. A replacement ROM that completes on the first edge returns the image's first beat on a restart. | [SoC assembly](../source/soc/rtl/system.sv) |
