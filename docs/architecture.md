# How Prism connects a system

Follow a request from a processor [tile](glossary.md) to memory and locate the file that controls each part.

## Before you start

- [The supplied SoC manifest, `configs/duo.toml`](../configs/duo.toml)
- [The supplied system manifest, `configs/system.toml`](../configs/system.toml)
- [Configuration](configuration.md)
- [Glossary](glossary.md)

## 1. Locate the parts

A [system](glossary.md) contains one or more independent [SoCs](glossary.md), clocks and board connections.
Each SoC contains one or more tiles, a [fabric](glossary.md), RAM, ROM and installed peripherals:

```text
Board pins and clocks            configs/system.toml
└── System
    └── SoC                      configs/duo.toml
        ├── Tiles                each a core with caches or uncached transports
        ├── Fabric               arbitration among tiles and bus masters
        ├── System bus           address routing
        ├── RAM and ROM
        └── Peripheral bus       installed devices
```

Each tile runs one [hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts); slot n is hart n.
Each SoC keeps its own RAM and peripheral state, even when SoCs share clocks or inputs.
The interactive datapath pages show the inside of each core:
[Base](https://nabudahab.github.io/Prism-Docs/#/architecture/datapath/base),
[Singlecycle](https://nabudahab.github.io/Prism-Docs/#/architecture/datapath/singlecycle) and
[Hazard3](https://nabudahab.github.io/Prism-Docs/#/architecture/datapath/hazard3).

Run:

```sh
make check configs/duo.toml
```

Expect `PASS check:` and a `Generated inputs:` line. That directory holds
`tiles.json`, which lists each slot's hart ID, tile manifest, core, ISA and data cache.

## 2. Change a setting in its owning place

Each setting has one owning file. Edit it there, then follow the
[rebuild table](configuration.md#after-a-hardware-change).

| Setting | Owning file |
| --- | --- |
| ISA and settings of one tile's core | Your SoC manifest's `[[tiles]]` block |
| Default core ISA and settings | `core.toml`; package implementation |
| Cache geometry and store-queue depth of one tile | Your SoC manifest's `[[tiles]]` block |
| Default cache geometry and store-queue depth | Cache component manifest `[microarchitecture]` |
| Fabric clean-line policy and register stages | Fabric manifest `[microarchitecture]` |
| Core and cache connections | Your SoC manifest's `[[tiles]]` block |
| Component sources, ports and capabilities | Component [manifest](glossary.md) |
| Tile, fabric and installed devices | Your SoC manifest |
| Storage addresses, sizes and [peripheral regions](glossary.md) | [Memory map](glossary.md) |
| DMA request numbers | Memory map `[dma_requests]` |
| Peripheral request routes | Your SoC manifest's peripheral `dma_requests` |
| SoC instances, board clocks and pin routes | Your system manifest |
| Device pads and clock-generation hardware | Platform files |
| How an FPGA architecture builds memories | [Architecture manifest](manifests.md#architecture-manifests) |
| Application sources and flags | Firmware project |

Peripheral RTL uses logical signals; the system manifest and platform files
assign package pins. After an edit, run `make check` on your SoC or system manifest:

```sh
make check configs/system.toml
```

Expect `PASS check:` with the manifest's path. Incompatible interfaces,
overlapping addresses and conflicting pin drivers stop the check with an error
that names the conflict, before any simulation or synthesis.

## 3. Follow a memory access

```text
tile ──cache_bus──► fabric ──memory port──► system bus ──► RAM
                      ▲                          ├───────► ROM
                      │                          └─MMIO──► peripheral bus ──► device
                      └───── bus master port ◄──────────────────────────────── DMA
```

A tile supplies instruction and data requests to the fabric.
Your SoC's two tiles share the `atomic_snoop` fabric. It serves tiles and bus
masters such as DMA in one round-robin rotation. For each cacheable data
transaction other than a write-back it snoops the other data caches: each looks up the line, reports its
state and supplies, downgrades or invalidates its copy as the request requires.
The fabric completes each line transaction before choosing another.
The direct fabric of `configs/base.toml` serves one tile and any bus masters,
snooping the tile's data cache for master beats in RAM.
The [channel contract](interfaces.md#instruction-and-data-channels) gives each
fabric's request order; the [coherent bus](interfaces.md#coherent-bus) gives the snoop rules.
The fabric hands the selected beat to the system bus on the
[memory port](interfaces.md#system-bus-and-targets). The system bus sends it to RAM,
ROM or MMIO.
Memory-mapped input/output (MMIO) means accessing a peripheral register through an address.
The peripheral bus selects the installed device at that address.

A [DMA](dma.md) register access follows that path to configure a channel. DMA
is a bus master: it drives its own port back into the fabric, which sends its
beats through the system bus to RAM, ROM or a peripheral register. The
[master contract](interfaces.md#bus-master-ports) and
[coherence rules](memory.md#bus-masters-and-cache-coherence) define completion and
software buffer handoff.

A cached load can complete inside the tile. A cached store can retire before its dirty line reaches RAM.
Use a core's fence and cleanup rules when software needs memory visibility.
[Memory](memory.md#caches-and-visibility) explains those rules;
[interfaces](interfaces.md) defines request stability and completion edges.

## 4. Connect clocks and reset

The tiles, fabric, RAM and ROM of a SoC share its CPU clock. Peripherals can use
a separate clock that your system manifest assigns, and so can each tile and a
device such as DMA. Domains of one rate [share one clock](configuration.md#share-one-clock). A tile
on its own clock reaches the fabric through a
[tile clock crossing](interfaces.md#tile-clock-crossing). Each block has its own reset,
released in its own clock domain. One sequencer per SoC asserts these resets
together and releases the tiles last. An installed [watchdog](watchdog.md)
resets only its own SoC, and its EXEMPT bits can keep the timer and selected
peripherals out of that reset.
[Clocks and reset](interfaces.md#clocks-and-reset) gives the clock crossings and
reset obligations.

## 5. Separate hardware and applications

The FPGA image contains the [boot service](glossary.md). Build applications independently against the exported [software target](glossary.md),
then upload them to RAM. Application edits need another build and upload; hardware edits need the
[corresponding rebuild steps](configuration.md#after-a-hardware-change).
The [firmware guide](firmware.md) owns application startup and SDK use.
