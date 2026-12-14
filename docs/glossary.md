# Glossary

Look up a Prism term, or find the upstream definition of a standard RISC-V, FPGA or tool term.

## Prism terms

Each term links to the section that explains it.

| Term | Meaning | Explained in |
| --- | --- | --- |
| Application | A C program built against a software target, in the directory that `make sdk` creates or in an independent project, whose `prism_ram_app_v4` image the boot service loads into RAM and starts. | [Firmware](firmware.md) |
| Architecture manifest | A TOML file that gives the source file with which one FPGA architecture builds each memory primitive, selected by a platform manifest's `architecture` key. | [Add an FPGA architecture's memories](memory.md#add-an-fpga-architectures-memories) |
| Beat | One transfer of up to eight bytes at an eight-byte-aligned address on a Prism bus. | [Instruction and data channels](interfaces.md#instruction-and-data-channels) |
| Bench | The SystemVerilog top module that tests one module and is named after it, such as `ram_tb` for `ram`. | [Run one bench or case](verification.md#4-run-one-bench-or-case) |
| Bench role | A name that a peripheral's component manifest declares in `[[bench_roles]]`, such as `gpio_a`, which gives SoC cases one installed instance's pins, base address, interrupt and EXEMPT bit. | [Shared component keys](manifests.md#shared-component-keys) |
| Boot service | The program in ROM that your SoC manifest's `boot_service` key selects: every [hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts) starts in it, hart 0 loads applications over UART, and it stays resident to handle their traps and interrupts. | [Runtime requirements](firmware.md#runtime-requirements) |
| Branch history table (BHT) | Base uses this table of saturating counters to predict the direction of a branch or JAL. | [Branch prediction](cores.md#branch-prediction) |
| Branch target buffer (BTB) | Base uses this table to remember the destination of a branch or JAL. | [Branch prediction](cores.md#branch-prediction) |
| Bubble | An empty pipeline slot that can reach retirement after the event that created it. | [Cycle attribution](verification.md#cycle-attribution) |
| Case | One named entry in a case table that sets one run's parameters, programs and conditions; `CASE=<name>` runs it alone. | [Change a case](verification.md#change-a-case) |
| Case table | The `<bench>.toml` file beside a bench that lists its cases under `[[cases]]`. | [Change a case](verification.md#change-a-case) |
| Component | A reusable part, such as a core, cache, fabric, bus or peripheral, whose manifest beside its RTL lists its sources, interfaces and capabilities. | [Manifests](build-system.md#manifests) |
| Direct connection | The way in which a core that keeps each waiting request unchanged, such as SERV, uses an uncached transport without request storage. | [Direct connection](interfaces.md#direct-connection) |
| Fabric | The component that arbitrates the tiles' and bus masters' memory requests and passes each beat to the system bus; `atomic_snoop` also keeps a tile array's data caches coherent, and `direct` serves one tile. | [Follow a memory access](architecture.md#3-follow-a-memory-access) |
| Fixture | The hardware a bench builds around the module under test for one case. | [Run one bench or case](verification.md#4-run-one-bench-or-case) |
| Hardware boundary | The part of a SoC that `synth`, `route` or `gls` builds or compares, which `BOUNDARY` selects from `core`, `tile`, `cpu` (tiles and fabric) and `soc`. | [Hardware boundaries](build-system.md#hardware-boundaries) |
| Interface ID | A versioned name, such as `prism_core_data_v1`, that two components must both declare to connect on that interface. | [Shared component keys](manifests.md#shared-component-keys) |
| Manifest | A TOML file that states one layer's decisions; your SoC manifest, your system manifest, tile manifests, component manifests and the memory map are all manifests. | [Manifests](build-system.md#manifests) |
| Memory map | The TOML file that your SoC manifest's `memory` key names, which sets the addresses and sizes of ROM, RAM and regions, the interrupt sources and the DMA request numbers. | [Memory map rules](memory.md#memory-map-rules) |
| Memory primitive | A small module, such as `lut_ram`, that RTL instantiates for a memory and that each FPGA architecture can build with its own source file. | [Use a memory in your RTL](memory.md#use-a-memory-in-your-rtl) |
| Parked hart | A hart that waits in the boot service, with machine software interrupts enabled, until another hart raises its software interrupt. | [Runtime requirements](firmware.md#runtime-requirements) |
| Performance profile | A simulation summary that counts retirements and attributes cycles without retirement to observed causes for each measured hart. | [Profile stalls and compare runs](verification.md#profile-stalls-and-compare-runs) |
| Program case | A case that runs a test program from RAM and, by default, compares its retirement records and final RAM with Spike. | [Write a test program](verification.md#write-a-test-program) |
| Region | A named, aligned address range in the memory map's `[mmio.regions]` table where your SoC manifest installs a device's registers. | [Memory map rules](memory.md#memory-map-rules) |
| Register description | The `[[registers]]` array in a peripheral's component manifest, from which Prism generates the register structures in `prism_memory_map.h`. | [Describe registers and ports](integration.md#2-describe-registers-and-ports) |
| Retirement record | The report a core publishes when an instruction retires or a trap is entered, giving its PC, encoding, register write and memory access; a halt record ends each run. | [Retirement report](interfaces.md#retirement-report) |
| ROM | The read-only storage that holds the boot service when your SoC manifest selects one; the memory map sets its address and size. | [RAM and ROM](memory.md#ram-and-rom) |
| Runner | A Python script that a component manifest lists in `[[test_runners]]`, which the suite runs beside the component's benches. | [Shared component keys](manifests.md#shared-component-keys) |
| SDK | The `sdk/` directory inside an application, holding its software target and Prism's PlatformIO platform; `make sdk` refreshes it. | [Firmware](firmware.md) |
| Slot | A numbered tile position in a tile array: slot n connects to fabric port n and runs hart n. | [Change the tile count or fabric](configuration.md#3-change-the-tile-count-or-fabric) |
| SoC | One chip design, described by your SoC manifest: one or more tiles, a fabric, RAM, ROM and peripherals. | [Locate the parts](architecture.md#1-locate-the-parts) |
| SoC assembly | The component that your SoC manifest's `assembly` key names, which supplies the SoC top module, reset control and clock crossings and declares the RAM, ROM and bus slots that your `[components]` table fills. | [SoC keys](manifests.md#soc) |
| Software target | The headers, linker script, ISA flags and runtime files that Prism exports from your SoC manifest for building applications; an SDK application keeps a copy in `sdk/target/`. | [Firmware](firmware.md) |
| Suite | What `make sim <manifest>` runs with no `BENCH`, `CASE`, `COVERS`, `PROGRAM`, `IMAGE` or `APP`: for a component, its benches, C examples and runners; for a SoC, those of its installed components, then its applicable cases; for a system, the suites of its UART bridges, then its applicable system cases. | [What the suite runs](build-system.md#what-the-suite-runs) |
| System | One or more SoC instances with their clocks, the connections between them and their board pins, described by your system manifest. | [Locate the parts](architecture.md#1-locate-the-parts) |
| Test SoC | A SoC or system manifest under `verification/configs/` or `testbench/` that tests build. | [Find a test bench](test-catalog.md) |
| Tile | A core with its instruction and data cache choices, described by a tile manifest; each tile runs one hart. | [Locate the parts](architecture.md#1-locate-the-parts) |
| Tile array | A SoC whose fabric declares `integration.tile_array`, such as `atomic_snoop`; the build places each tile in a numbered slot, even when `num_tiles = 1`. | [Change the tile count or fabric](configuration.md#3-change-the-tile-count-or-fabric) |
| Tile clock crossing | The bridge that carries one tile's memory channels and coherence sideband between that tile's own clock domain and the fabric clock, placed when your system manifest's `tile_clocks` gives the tile a domain other than the SoC's CPU clock. | [Tile clock crossing](interfaces.md#tile-clock-crossing) |
| Uncached transport | The `uncached` component, which fills a tile's `instruction_cache` or `data_cache` key and passes each core access to the fabric as one beat without storing lines. | [Change caches](configuration.md#change-caches) |

## RISC-V, FPGA and tool terms

| Term | Upstream definition |
| --- | --- |
| ABI (`ilp32`, `ilp32e`) | [GCC RISC-V options: `-mabi`](https://gcc.gnu.org/onlinedocs/gcc/RISC-V-Options.html#index-mabi-6) |
| ACLINT | [RISC-V ACLINT specification](https://github.com/riscv/riscv-aclint) |
| AMO | [RISC-V ISA: atomic memory operations](https://docs.riscv.org/reference/isa/v20260120/unpriv/a-st-ext.html#sec:amo) |
| CSR, Zicsr | [RISC-V ISA: Zicsr](https://docs.riscv.org/reference/isa/v20260120/unpriv/zicsr.html#csrinsts) |
| FENCE | [RISC-V ISA: FENCE](https://docs.riscv.org/reference/isa/v20260120/unpriv/rv32.html#fence) |
| FENCE.I, Zifencei | [RISC-V ISA: Zifencei](https://docs.riscv.org/reference/isa/v20260120/unpriv/zifencei.html#zifencei) |
| Hart | [RISC-V ISA: harts](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts) |
| I2C | [NXP UM10204: I2C-bus specification](https://www.nxp.com/docs/en/user-guide/UM10204.pdf) |
| ISA string, such as `rv32imac_zicsr_zifencei` | [RISC-V ISA: naming conventions](https://docs.riscv.org/reference/isa/v20260120/unpriv/naming.html#naming), [GCC RISC-V options: `-march`](https://gcc.gnu.org/onlinedocs/gcc/RISC-V-Options.html#index-march-11) |
| Litmus test | [RISC-V ISA: litmus tests](https://docs.riscv.org/reference/isa/v20260120/unpriv/mm-eplan.html#litmustests) |
| LLVM Snippy | [LLVM Snippy instruction sequence generator](https://github.com/syntacore/snippy) |
| LR/SC | [RISC-V ISA: load-reserved and store-conditional](https://docs.riscv.org/reference/isa/v20260120/unpriv/a-st-ext.html#sec:lrsc) |
| MESI | [MESI protocol](https://en.wikipedia.org/wiki/MESI_protocol) |
| `mhartid` | [RISC-V ISA: `mhartid`](https://docs.riscv.org/reference/isa/v20260120/priv/machine.html#2-1-1-5-hart-id-mhartid-register) |
| `mie`, `mip` | [RISC-V ISA: `mip` and `mie`](https://docs.riscv.org/reference/isa/v20260120/priv/machine.html#2-1-1-9-machine-interrupt-mip-and-mie-registers) |
| `misa` | [RISC-V ISA: `misa`](https://docs.riscv.org/reference/isa/v20260120/priv/machine.html#misa) |
| MRET | [RISC-V ISA: trap-return instructions](https://docs.riscv.org/reference/isa/v20260120/priv/machine.html#otherpriv) |
| MSI | [MSI protocol](https://en.wikipedia.org/wiki/MSI_protocol) |
| RVWMO | [RISC-V ISA: RVWMO memory model](https://docs.riscv.org/reference/isa/v20260120/unpriv/rvwmo.html) |
| SDF, timing simulation | [AMD UG900: running timing simulation](https://docs.amd.com/r/2025.2-English/ug900-vivado-logic-simulation/Running-Timing-Simulation) |
| Slack, WNS | [AMD UG906: timing metrics](https://docs.amd.com/r/en-US/ug906-vivado-design-analysis/Timing-Metrics) |
| Spike | [Spike RISC-V ISA simulator](https://github.com/riscv-software-src/riscv-isa-sim) |
| WFI | [RISC-V ISA: wait for interrupt](https://docs.riscv.org/reference/isa/v20260120/priv/machine.html#wfi) |
