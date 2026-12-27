# Tile and memory interfaces

Use this reference to connect a [tile](glossary.md), [fabric](glossary.md) or peripheral without losing requests or repeating side effects.
The linked interface headers define the signal contracts.

## Interface IDs

Two components connect only when both manifests name the same interface ID.
`make check` compares the IDs before any connected RTL is simulated or synthesized.

| Interface ID | Contract | Manifest keys that name it |
| --- | --- | --- |
| `prism_core_instruction_v2` | [icache_if.vh](../source/contracts/interfaces/icache_if.vh) | Core and cache `interfaces.instruction` |
| `prism_core_data_v1` | [dcache_if.vh](../source/contracts/interfaces/dcache_if.vh) | Core and cache `interfaces.data` |
| `prism_cache_fabric_v1` | [cache_fabric_if.vh](../source/contracts/interfaces/cache_fabric_if.vh) | Core and fabric `interfaces.cache`; cache `interfaces.fabric` |
| `prism_coherent_bus_v1` | [coherent_bus_if.vh](../source/contracts/interfaces/coherent_bus_if.vh) | Core, data cache and fabric `interfaces.coherent` |
| `prism_retirement_v1` | [datapath_report_if.vh](../source/contracts/interfaces/datapath_report_if.vh) | Core and SoC assembly `interfaces.report` |
| `prism_blocking_memory_v2` | [memory_port_if.vh](../source/soc/interfaces/memory_port_if.vh) | Fabric and system bus `interfaces.memory`; SoC assembly `interfaces.fabric` |
| `prism_ram64_debug_v3` | [memory_port_if.vh](../source/soc/interfaces/memory_port_if.vh) and the [RAM debug port](#physical-ram-debug-port) | RAM `interfaces.memory` |
| `prism_external_ram64_v1` | [External RAM controller](#external-ram-controller) | RAM and board controller `interfaces.memory` |
| `prism_rom64_v2` | [memory_port_if.vh](../source/soc/interfaces/memory_port_if.vh) | ROM `interfaces.memory` |
| `prism_mmio64_v1` | [mmio_if.vh](../source/soc/interfaces/mmio_if.vh) | Peripheral `interfaces.mmio`; peripheral bus `interfaces.devices`; fabric `interfaces.master`; `bus_master.interface` |
| `prism_dma_request_v1` | [DMA request lines](#dma-request-lines) | Peripheral `dma_requests.<output>.interface`; `dma_controller.interface` |
| `prism_level_irq_v1` | [MMIO and clock crossing](#mmio-and-clock-crossing) | Peripheral `interrupt.interface` |
| `prism_soc_reset_v2` | [SoC reset sources](#soc-reset-sources) | Peripheral `reset_source.interface` |

## Tile ports

Each tile runs one [hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts); slot n is hart n.
The [SoC assembly](glossary.md) connects a tile by these names; the core manifest's
`entrypoints.tile.top` supplies its module name.
Use active-high interrupt levels synchronous to `clk` and tie unused inputs low.

| Name | Direction at tile | Meaning |
| --- | --- | --- |
| `CORE_ID`, `HART_ID` | Parameters | Instance and architectural hart identity |
| `RESET_PC` | Parameter, 32 bits | Initial PC; [SoC](glossary.md) supplies ROM base |
| `EXTENSIONS` | Optional parameter, 26 bits | Base bench input; the SoC assembly leaves its default, the package-derived MISA mask |
| `clk`, `n_rst` | Inputs | Clock and asynchronous active-low reset |
| `cache_bus` | Interface | Instruction/data requests and responses |
| `report` | Producer interface | [Retirement records](glossary.md) |
| `soft_irq`, `timer_irq`, `external_irq` | Inputs | Synchronous interrupt levels |
| `halted`, `flushed` | Outputs | Final stop and completed cleanup |
| `coherent` | Interface | [Coherence sideband](#coherent-bus) of the data cache |

The [core tutorial](adding-a-core.md) shows all ports in a complete module.

## Direct and cached cores

A core component's `tile` entry point, its core adapter, connects the CPU to
`cache_bus` in one of two ways. The core manifest's `interfaces` decide which,
and the tile manifest's cache keys must match:

| Core manifest declares | Tile `instruction_cache` and `data_cache` | Fabrics |
| --- | --- | --- |
| Not both `interfaces.instruction` and `interfaces.data` | Both `false`; the adapter drives `cache_bus` itself | Fabrics without a tile array, as one tile |
| Both | Each names a cache component with matching IDs | Any fabric |

`make check` rejects a cache component on a core without both channel
interfaces, and `false` on a core with them. To run a core with both interfaces
without caches, name `source/caches/uncached/component.toml` in both keys: it
forwards each access to the fabric as one beat and stores no lines. The supplied
cores declare both interfaces.

A tile-array fabric, such as the `atomic_snoop` fabric of `configs/duo.toml`, requires
both channel interfaces in every slot and a data cache whose `interfaces.coherent`
matches the fabric's. Slots may use different cores and ISAs. Each slot compiles
its own copy of its core's and caches' Prism sources, under slot-prefixed module
names, with the packages and interfaces that differ between slots made private
to the slot. `cache_fabric_if`, `coherent_bus_if` and `datapath_report_if` cross
the slot boundary, so every slot must use identical definitions of them. Slots
with `[vendor]` sources, such as Hazard3 and SERV, may use the same or different upstream
cores; [vendor keys](manifests.md#core-components) describe the copies that the
build compiles. The supplied SoC assembly accepts
one tile on any other fabric. A direct-adapter core therefore runs as one tile on
a fabric such as `direct`, whose [bus master ports](#bus-master-ports) serve DMA
when the tile's data cache declares `interfaces.coherent`.
With A in its ISA, a slot's core runs beside other tiles only when its manifest
declares `capabilities.shared_memory_atomics = true`.

## Core and cache channels

Contracts: [icache_if.vh](../source/contracts/interfaces/icache_if.vh) and
[dcache_if.vh](../source/contracts/interfaces/dcache_if.vh).
A core adapter that declares both channel interfaces drives these channels; each
tile cache key names the component on the other side, as
[direct and cached cores](#direct-and-cached-cores) describes.

An instruction lookup takes a word-aligned byte address. A rising edge with
`hit` supplies the 32-bit word as `read_data` and the whole aligned 8-byte beat
as `read_beat`, with the lower-addressed word in bits 31:0. Both data outputs
are unspecified without a hit. For a PC at byte offset 2, request the word
containing that halfword. Hold the enabled lookup until an edge with `hit` or
`access_fault`, or redirect it. A pending fabric beat drains across a redirect;
a hit or fault completes only the enabled lookup to which it belongs.
Hold `invalidate` through a rising edge with `invalidate_done` high, then
hold it low through a rising edge before requesting another invalidation.

A core that can finish a miss later raises `defer_ready` on that channel. The
cache may then answer an access with `deferred` instead of holding it: the
access leaves the port, the core can enable its next access on the next cycle,
and the deferred one finishes on a later edge with `completion`. Up to two
accesses are deferred at once. Instruction lookups complete in the order they
were deferred. A data access gives each access a one-bit `access_id`, and its
completions can arrive in any order except that accesses to one line finish in
order. The data channel can also answer the access waiting behind the port in
the same cycle, through the `next_*` signals. Enable maintenance only with no
access deferred. A core that keeps `defer_ready` low sees only `hit` and
`access_fault`, and every supplied cache works with it.

Give each data access a probe on the preceding rising edge. Raise `probe_accept`
with maintenance inactive and use the same byte address and size for the probe
and access. The core may present the next probe early. While an access is
enabled, only its `hit` edge can accept that probe. After a fault, the next probe
can take effect once the core releases the faulted access. Hold the enabled
request and its fields, including low-packed store data, through the edge with
`hit` or `access_fault`.
`hit` is a store's commit point, including a store that a data cache's
[store queue](memory.md#store-queue) writes into the cache later.
LR, SC and AMO instructions use ordinary reads and writes; an AMO is a read
followed by a separate write of the same word. The core holds the LR
reservation. `lock` protects the SC or AMO
from competing data accesses to its line. The core raises it with the address
and starts its accesses once `lock_wait` is low. It stays low until the locked
write completes. The core holds `lock` after the write until
`lock_wait` rises, when the write has reached the line. A cache drains its store
queue before it locks, then passes the lock to the fabric through the coherent
bus. `snooped` and `snooped_address` report each lookup another requester makes,
so the core can end an LR reservation in that line. A core whose atomics need no
lock, because no other hart or bus master writes the RAM they use, ties `lock` low
and ignores `lock_wait`. Hazard3's adapter raises `lock` at its exclusive read
and holds it for a bounded window while it waits for the paired exclusive write,
as [Hazard3's native CPU reference](hazard3.md#native-cpu-reference) describes.
Hold `clean` until its completion, then release it before another clean. Hold `halt`, the terminal cleanup request, until reset; it has
priority over `clean`. The headers define the precise
edges, failed-refill handling and lost-writeback reporting.

Every supplied tile exposes the [coherent bus](#coherent-bus) as `coherent`. A
cache that declares `interfaces.coherent` implements that contract, and its core
adapter declares the same interface ID. `probed_data`, `nonblocking_data` and the
`uncached` transport declare it. `live_data` drives idle requests and miss answers on the
sideband without declaring it, so it runs only on the direct fabric.

The [nonblocking data cache](memory.md#nonblocking-data-cache) accepts the
same hart interface through its tile adapter. A core using the engine directly
can keep two requests outstanding through
[nonblocking_data_if.vh](../source/caches/nonblocking_data/rtl/nonblocking_data_if.vh).
Hold a request through the rising edge with `valid` and `ready`. Assign distinct
IDs to requests awaiting responses. Consume each `response` on its edge, even
on acceptance. A later hit can return first. A posted RAM store completes on
acceptance and reports a subsequent loss through `writeback_failed`.

## Instruction and data channels

Contract: [cache_fabric_if.vh](../source/contracts/interfaces/cache_fabric_if.vh).
The tile drives instruction read/address and data read/write/address/write-data/mask.
The fabric drives wait, error and read data on each channel.

Each channel carries one aligned 64-bit [beat](glossary.md).
Hold all request fields through a rising edge with the request active and `wait = 0`.
That edge completes the beat; withdraw it or supply the next beat afterwards.
Identical requests on consecutive completion edges are separate transfers.

```text
rising clk edge       E0       E1       E2*      E3       E4*
data_read             1        1        1        1        1
data_address          A========A========A        B========B
data_mask             f0=======f0=======f0       0f=======0f
data_wait             1        1        0        1        0
data_error            -        -        0        1        1
data_read_data        X        X        D        X        X
                                       success           error
```

At E3, error alone cannot complete the request because wait is still high.
Consume read data only on a successful completion.
An error supplies neither retry nor rollback of earlier beats.

`data_mask[b]` selects byte `address + b` in bits `[8*b +: 8]` for reads and writes.
For an RV32 word at `A + 4`, use beat address `A`, mask `8'hf0` and the upper payload half.
Instruction reads and cache-line beats select all eight bytes.
Device reads can consume state, so their byte masks matter too.

The channels have no shared issue order.
The direct fabric gives data priority when idle and holds its chosen channel until completion.
Fetch progress requires gaps between data transactions and a completing target.
`atomic_snoop` rotates among requesters and serves a tile's data request before
its line lock and its fetch, among eligible requests.
A fresh line lock yields to requesters that a held lock has kept waiting on
that line. Waiting locks remain in the round-robin rotation.
Every fabric holds the selected command and payload unchanged through downstream completion.
The interface supplies no fairness, timeout, snoop or external reservation invalidation.

A successful fabric write acknowledges the target operation; a cached CPU store can retire before that write occurs.
Asserting shared reset discards pending responses even if a target operation already occurred.

### Direct connection

A transport can offer a second mode that joins the hart to the fabric without storing a
waiting request. Its module has a parameter `DIRECT`, 0 by default, and its manifest entry
point lists `PRISM_ICACHE_DIRECT` or `PRISM_DCACHE_DIRECT` in `integration.defines`.
A core adapter sets `DIRECT = 1` only where that name is defined and only for a hart that
keeps the terms in [icache_if.vh](../source/contracts/interfaces/icache_if.vh) and
[dcache_if.vh](../source/contracts/interfaces/dcache_if.vh): it holds each request until the
request completes, starts maintenance only between requests and places data in byte lanes.
Every other pairing uses the ordinary connection. The `uncached` component offers both
names, and the SERV tile uses them.

## Coherent bus

Contracts: [coherent_bus_if.vh](../source/contracts/interfaces/coherent_bus_if.vh) and
[coherence_pkg.vh](../source/contracts/packages/coherence_pkg.vh).
Instruction and data beats use `cache_bus`; `coherent` qualifies line transactions
and carries peer lookups. `atomic_snoop` connects each tile's `coherent` port.
All participants share `clk` and asynchronous active-low `n_rst`; reset them together.
A tile on its own clock reaches the bus through a
[tile clock crossing](#tile-clock-crossing), which is the participant on `clk`.

| Signals | Driven by | Meaning |
| --- | --- | --- |
| `request` | Cache | Coherence meaning of the current data beat, or ownership upgrade |
| `shared`, `upgrade_wait` | Bus | Peer holds the refill line; ownership upgrade still waiting |
| `snoop_command`, `snoop_address` | Bus | Lookup, invalidation or failed-write notice |
| `snoop_response`, `snoop_line` | Cache | Registered answer and captured two-beat line |
| `lock`, `lock_address` | Cache | Block other requesters' data transactions on the line except write-backs |
| `lock_wait` | Bus | The lock has not taken effect yet |

`COHERENT_READ` (BusRd), `COHERENT_READ_EXCLUSIVE` (BusRdX) and
`COHERENT_WRITEBACK` qualify a full line of data beats in ascending address
order, starting at the line base. The allocating data caches and fabric share
the [coherent line size](configuration.md#change-caches). Hold the qualifier
through the last beat. On a fabric that declares `capabilities.paced_line_beats`,
a write-back may hold both data enables low between beats while the fabric
keeps ownership of the line transaction. On other fabrics, present each beat
immediately after the preceding completion.
`data_wait` and `data_error` define completion and failure as above. An error
on any beat ends the line transaction. `COHERENT_NONE` accompanies a
[nonallocating beat](#nonallocating-beats) or an idle data channel.
`COHERENT_UPGRADE` (BusUpgr) holds both data enables low and uses `data_address`
to name the line. Hold the qualifier and address through a rising edge with
`upgrade_wait = 0`, which completes ownership acquisition without a data beat.
`shared` is valid on each successful refill edge and means a peer holds the line.
A cache raises `lock` with `lock_address` for one atomic. The bus lowers
`lock_wait` once no other requester's transaction on that line is in progress and
no other lock holds it. While the lock is held, other requesters' data transactions
on that line wait, except for write-backs. Instruction fetches remain eligible.
To execute code written to the line, follow the [instruction visibility rules](memory.md#caches-and-visibility).
Hold `lock_address` stable and drop `lock` for a cycle before locking another
line. Lock only with an empty store queue.

Without peers, as on the direct fabric, the SoC assembly ties `shared`, `upgrade_wait`,
`lock_wait`, `snoop_command` and `snoop_address` to zero. Zero is `SNOOP_NONE`, and
zero `upgrade_wait` grants an upgrade immediately. This also serves a private MSI
cache, whose clean lines remain SHARED until its next ownership request.

For a read or ownership request, the bus commands every peer to look up the line.
`SNOOP_READ` makes a resident line SHARED; `SNOOP_INVALIDATE` makes it INVALID.
As [coherent_bus_if.vh](../source/contracts/interfaces/coherent_bus_if.vh) states,
a peer answers from registers at least one cycle later and drives `SNOOP_PENDING`
until then, even while waiting for its own request. It reports the line's state
before the lookup as `SNOOP_MISS`, `SNOOP_CLEAN` or `SNOOP_DIRTY`, presents a clean
or dirty line in `snoop_line`, and holds that answer while the bus holds the
command. The bus waits until no peer answers `SNOOP_PENDING`. At most one peer
answers `SNOOP_DIRTY`.
A cache may withdraw a request before its first beat only while handling a snoop.
An uncached participant owns no lines and holds `SNOOP_MISS` with zero line data,
including during reset; its answer can be combinational.

The bus serves a complete transaction through its last beat and leaves an idle
cycle between transactions. Snoops reach a cache only during another requester's
transaction, with a `SNOOP_NONE` cycle between lookups. A store merges into a line
only after gaining sole ownership; until then it stays private to its hart, as the
[store queue](memory.md#store-queue) describes.

A dirty peer supplies each beat while the bus writes it to memory. The
[clean-line policy](memory.md#choose-the-clean-line-source) chooses memory or a
peer when holders are clean. `SNOOP_WRITE_FAILED` tells a dirty supplier to drop
its line and report the loss to its hart. A failed first write falls back to
memory. Once the requester has consumed a beat, a failed write fails its refill.
A queued store whose
refill fails reports a lost store through the cache's writeback-error channel.
The header defines all completion, reset and forward-progress obligations.

### Tile clock crossing

Contract: [tile_fabric_cdc.sv](../source/soc/buses/rtl/tile_fabric_cdc.sv).
Your system manifest's [`tile_clocks`](manifests.md#system) can run each tile on
its own clock domain. The SoC then places one crossing between that tile and the
fabric. The tile sees the crossing as its fabric; the fabric sees it as the tile.
The crossing carries both `cache_bus` channels and, on a coherent fabric, the
`coherent` sideband. Each direction of each channel is one toggle with a held
payload, as in the [MMIO clock bridge](#mmio-and-clock-crossing).

| Rule | Reason |
| --- | --- |
| The fabric declares `capabilities.paced_line_beats` | The crossing waits for the tile to present each successive write-back beat |
| The assembly lists the fabric's cache and coherent interfaces in `tile_clock_crossing.interfaces` | Only listed interfaces cross |
| Reset the tile and fabric together; release the fabric first | Reset discards transport state |
| Keep the tile clock running while the SoC resets | The reset sequencer waits for an edge in every domain |

The crossing reads all beats of a line refill without waiting for the tile, and
it answers each snoop with the tile's registered answer. While the tile is held
in reset the crossing answers `SNOOP_MISS` itself. A tile can withdraw a waiting
lock and raise another after one tile cycle low. The later lock waits for its
own grant, however many lock requests fit in one fabric cycle. Each
crossed transaction costs synchronizer edges in both domains, so a tile on
its own clock sees longer memory latency than a tile on `clk`.

### Nonallocating beats

The `uncached` transport and bus masters send nonallocating beats, which keep
their byte masks. For such a beat inside the cacheable RAM window, `atomic_snoop`
snoops the other data caches within the same transaction: a read leaves holders
SHARED and a write invalidates them. A MODIFIED holder's whole line is written to
memory before the masked beat accesses memory, so cached and cacheless requesters
can share data. If memory rejects that line, the beat completes with error and
reaches no target; [memory errors](memory.md#memory-errors) covers the holder's side.
ROM and device beats bypass snoops.

## Bus master ports

A peripheral bus master, such as DMA, is an `mmio_if.host` whose device is the
memory fabric. It holds no cache line and supplies aligned eight-byte addresses,
byte enables and read/write requests using the [MMIO completion rules](#mmio-and-clock-crossing).
Each port has one outstanding beat. The selected target must eventually complete;
the port supplies no timeout.
The SoC assembly connects these ports to a fabric that declares them: a coherent
tile-array fabric, or a one-tile fabric whose tile's data cache declares a
[coherent bus](#coherent-bus) port. `make check` rejects a bus master elsewhere.

`atomic_snoop` accepts `masters[max(1, NUM_MASTERS)]` alongside its tile ports.
It serves tiles and masters in one round-robin rotation, numbered tiles first,
then masters in port order. Master beats follow the
[nonallocating-beat rules](#nonallocating-beats).

The direct fabric accepts the same `masters` array beside its one tile and
receives that tile's coherent bus port. It serves masters in round-robin order
and alternates them with the tile: a master waiting when a tile beat completes
goes next. A master transaction starts only between the tile's transactions,
never between the beats of a line and never on a line the tile locks. Inside
the cacheable RAM window it snoops the tile's data cache first and follows the
same nonallocating-beat rules. A tile upgrade requested during a master
transaction waits for it to finish.
Each successful beat applies its target operation once; a read and subsequent
write are separate transactions. The [memory rules](memory.md#bus-masters-and-cache-coherence)
cover buffer handoff and instruction visibility.

Present every master beat to the fabric in its CPU `clk` domain. When a master's
device runs on another clock domain, its port crosses
through its own MMIO clock bridge, requests toward the CPU clock and responses
back. Apply the [shared reset and payload constraints](#mmio-and-clock-crossing) to
these crossings as well as to CPU register accesses. The fabric uses its own `clk`
and `n_rst`; the master interface's clock and reset fields do not clock the fabric.

Peripheral bus masters reset with the fabric when the watchdog requests a SoC
reset; an interrupt-only expiry leaves an active transfer running. Reset cancels
their outstanding commands; target operations already accepted retain their
effects. Reinitialize a transfer after reset.

## DMA request lines

`prism_dma_request_v1` carries active-high levels in the peripheral bank's clock
domain. A source asserts a request when it can supply or accept one unit.
After the peripheral access completes, the level must indicate readiness for the
next unit. For example, UART TX drops its request after accepting a byte. UART
RX keeps its request high if a replacement byte arrives on the consuming edge.
In SPI, I2C and the ADC, starting a frame or command, or consuming the received
byte or sample, lowers the request until the next unit is ready.
The DMA checks the level before starting each unit. Once started, the unit's read
and write proceed independently of the level. Give each peripheral register one
software or DMA consumer at a time so another consumer cannot take a requested unit.

Request zero selects unpaced movement; lines 1–31 are routed by
[manifest bindings](manifests.md#soc). Request levels stay within the peripheral
bank when master beats cross to the CPU clock. Keep the source on the peripheral
clock. A DMA on [its own clock](#clocks-and-reset) samples each line there.

## System bus and targets

The [memory port](../source/soc/interfaces/memory_port_if.vh) connects the fabric
to the system bus and the system bus to RAM and boot ROM. The system bus sends
peripheral requests over [MMIO](#mmio-and-clock-crossing) to the peripheral bus.

Drive `valid` with a fetch, read or write operation, an 8-byte-aligned address,
byte enables and write data. Hold the request through the rising edge where
`valid` and `complete` are both high. Sample `error` on that edge and read data on
a successful read or fetch. Each port holds one outstanding beat. Consecutive
identical requests count as separate beats when each completes.

```text
rising clk edge       E0       E1       E2*      E3       E4*
valid                 1        1        1        1        1
address               A========A========A        B========B
complete              0        0        1        0        1
error                 -        -        0        -        1
read_data             -        -        D        -        -
```

The system bus captures A at E0 and completes it at E2. B starts at E3 and completes
with an error at E4. A target may also complete on the first edge that sees a
request, E0 or E3 here. The system bus passes a RAM or ROM completion to the
requester on the target's completion edge, so each beat reaches the target once.
The system bus rejects misaligned beats, reserved operations,
ROM writes, MMIO fetches and addresses outside installed RAM, ROM and the MMIO
aperture. The peripheral bus rejects unused MMIO addresses with MMIO latency. Target side effects may precede
completion. Hold requester `valid` low during reset.

Count latency from presentation to the consuming edge, including the first following edge.
With the supplied BRAM, RAM reads take `LAT + 1` edges and writes take `LAT + 2`. Set `LAT` from 1 to 16
under `[parameters]` in a `ram_tb` bench description. The SoC top passes its
`RAM_LAT` parameter, default 1, to `LAT`. Set `RAM_LAT` in a `system_tb` bench description
([example](verification.md#two-hart-shared-memory-program)). The bench key
`memory_latency` sets the memory model of a core or tile program bench instead.
Every read of the supplied boot ROM takes three edges, including adjacent reads
of the same address. Another RAM or ROM component completes, with or without an
error, on its own completion edge. A request that the system bus rejects takes
two edges. The system bus captures an MMIO endpoint's completion
and returns it on the following CPU edge. An endpoint ready at once takes two
edges. The supplied peripheral bus adds its own reply edge. With shared clocks, the
[register stage](#mmio-and-clock-crossing) in front of it adds one edge each way, so a
peripheral ready at once takes five CPU edges. A clock crossing adds the bridge's
request and response synchronization instead.
RAM storage survives reset; its protocol state resets, and a write already staged
for the next RAM edge still completes.

### Test master

A testbench drives the SoC's `test_port` using the same memory port contract.
At an idle system bus, a test request has priority over a fabric request. Once
captured, the requester keeps the grant through completion and receives the
reply on its own port. For a mapped 32-bit access, align the address down to
eight bytes and set `byte_enable` to `0x0f` or `0xf0` according to byte address
bit 2. Put write data in the selected half and take read data from that half.
Keep caches quiescent and clean dirty lines before accessing cached RAM,
since the test port enters at the system bus. After a test write, invalidate
affected cache lines before normal traffic resumes. Tie `valid` low when the
test master is unused. The separate SoC `halted` output reports when every
hart has halted and finished cleanup.

### Physical RAM debug port

The on-chip RAM debug port indexes 32-bit words from the start of physical RAM.
`dbg_addr` has `$clog2(RAM_BYTES / 4)` bits. A rising `clk` edge samples the address
and updates `dbg_data_out`. An address outside installed RAM reads as zero.
Clean dirty caches before observing their stores through this port.

A loader holds the CPU, fabric and RAM target in reset and allows the RAM
reset to settle while `clk` runs. Drive `dbg_write` and `dbg_data_in` through
the rising edge that writes the indexed word. The same edge reads the word's
prior value. A staged bus write takes priority, and an index outside RAM
discards the debug write. Lower `dbg_write` before releasing reset.
Board adapters tie off the write inputs.

## MMIO and clock crossing

Contract: [mmio_if.vh](../source/soc/interfaces/mmio_if.vh).
The host supplies `clk`, `n_rst`, valid, write, address, data and byte enables.
The device supplies ready, error and read data.
Hold the full request through the rising edge with `valid && ready`.

```text
rising bus.clk edge   E0       E1       E2*      E3       E4*
valid                 1        1        1        1        1
write                 1        1        1        0        0
address               A========A========A        B========B
ready                 0        0        1        0        1
error                 0        0        0        1        1
                                       write once        failed read
```

Raw addresses name aligned eight-byte beats; RV32 register offsets choose a half through byte enables.
The peripheral register description defines legal masks and read side effects.
An error completion performs no bus-requested register operation; autonomous activity continues.
A device must eventually assert ready for forward progress.

When the peripherals share the CPU clock, a register stage carries each register
access to the peripheral bus: one edge captures the request, and one edge after the
bus completes returns the response. These two edges keep the fabric's address
decode and a device's register enables in separate clock cycles. On separate clocks, the MMIO clock bridge
carries one request and one response between them.
The peripheral bus captures the device response and completes its host on the next
peripheral edge. It removes device valid during this reply so the operation executes once.
With the clock bridge, device completion and CPU response consumption also include
the bridge's synchronization edges.
Constrain the stable request/response payload across the crossing, and reset
both sides as [clocks and reset](#clocks-and-reset) describes.
Each device's MMIO transport resets with the crossing, while an exempt device
keeps its state. A device operation
applies only on its own error-free `valid && ready` edge: selected write bytes merge
once and side-effecting reads consume once. Reset before that edge cancels the
operation. Reset after it preserves the effect in an exempt device, even if the CPU
never receives its response. Firmware must inspect device state before retrying an
interrupted operation. Reset never waits for a stalled transaction. Device pins and
IRQ levels continue independently of the discarded transport state.

The MMIO bridge does not synchronize peripheral pins or interrupt levels.
Retain interrupt events until software acknowledges them. Controller bit h reaches
`cpu.soft_irq[h]` and hart h. Without a controller those bits are zero.
The direct SoC `soft_irq` pin is synchronous to `clk` and ORs into every hart;
MSIP_CLEAR cannot clear a level held on that pin.

### Peripheral pins

Each peripheral component [manifest](glossary.md) defines its pin directions, widths, idle values and asynchronous inputs.
The SoC's `connections` names its top-level ports. A system input net feeds one
or more input ports of matching width. An output net exposes one output port.
Neither net direction connects a SoC output internally to another SoC's input.
Use `board.pins` to bind a net or endpoint to a physical resource. To share one
serial upload port among SoCs, use the [UART bridge](uart_upload.md#3-upload-to-several-socs).
Keep sideband signals in the peripheral clock domain unless the interface specifies an asynchronous input.

| Connection | Obligation |
| --- | --- |
| I2C | Input resolved SCL/SDA; drive-low enables pads tied to zero; fit pull-ups |
| SPI/QSPI | Route input/output/enables together; keep DIVIDER within the board timing contract |
| ADC | Present sample, channel and valid coherently at one peripheral edge |
| Watchdog | Hold a board-domain request until every selected reset is acknowledged |

SPI captures inputs at the peripheral edge that raises SCK internally, before
the rising transition reaches the pad. The peer launches subsequent bits on
falling SCK. Provide the first bit before that internal sample edge and meet CS
setup, hold and turnaround requirements separately. Board timing includes FPGA
SCK propagation, device clock-to-data delay and both board traces. Firmware keeps
DIVIDER at least the system manifest's `board.spi` minimum throughout a transfer.
See [Nexys Video timing](../source/platform/nexys_video/README.md#spi-and-qspi-return-timing).

## Clocks and reset

A SoC's tiles, fabric, system bus, RAM and ROM share the CPU clock `clk`.
Peripherals can run on a separate peripheral clock that your system manifest
assigns with `peripheral_clock`, each tile can run on its own clock that
`tile_clocks` assigns, and a device can run on its own clock that `device_clocks`
assigns. Each block receives its own asynchronous
active-low reset with synchronous release in its own clock domain.
When the peripheral clock differs from `clk`, signals cross into the CPU domain
as follows:

| Signal | Crossing |
| --- | --- |
| CPU register accesses | One [MMIO clock bridge](#mmio-and-clock-crossing) per SoC |
| Bus master beats | One MMIO clock bridge per [master port](#bus-master-ports) |
| Each hart's software interrupt and the shared timer and external levels | Two receiving-clock flops per level |
| Direct `soft_irq`, `timer_irq` and `external_irq` SoC inputs | None; drive them synchronous to `clk` |
| [DMA request lines](#dma-request-lines) | None from a source to a DMA on the peripheral clock |
| Register accesses to a device on its own clock | One MMIO clock bridge from the peripheral bus |
| Bus master beats of a device on its own clock | One MMIO clock bridge straight to `clk` |
| Interrupt level of a device on its own clock | Two peripheral-clock flops |
| DMA request lines into a DMA on its own clock | Two DMA-clock flops per line |
| A tile's memory channels and coherence sideband, on its own clock | One [tile clock crossing](#tile-clock-crossing) per tile |
| Interrupt levels into a tile on its own clock | Two tile-clock flops per level, from any source domain |
| Halted and flushed from a tile on its own clock | Two `clk` flops |

A device on its own clock lowers its interrupt level on the clock edge that
completes the register access clearing the cause. The level then reaches the
interrupt controller before the CPU sees that access complete.

Assert both resets of an MMIO clock crossing together, then release each in its
receiving clock domain. Reset clears control and cache state and discards dirty
cache data; RAM contents remain. Clean or save data before a reset if it must
survive.

An installed [watchdog](watchdog.md) can reset its own SoC and restart the
application that RAM still holds; other SoCs keep running. The tile, caches,
fabric, system bus, RAM control, interrupt controller and bus masters always
reset, and EXEMPT bits preserve the timer and selected peripherals. The
watchdog counts and sequences resets on the peripheral clock. The sequence waits
for a clock edge in every affected domain, so keep every affected clock running.

### SoC reset sources

A peripheral with `reset_source.interface = "prism_soc_reset_v2"` drives its named
one-bit `request_port` until the sequencer raises `acknowledge_port`. Its
`board_reset_port` resets request, cause and exemption state independently of its
counting-part bus reset. `exempt_port` supplies the map-sized packed word array frozen on the request edge;
`exempt_words_parameter` and `exempt_mask_parameter` name the corresponding count
and installed-bit mask parameters. Board reset asserts with the other input resets
and releases in the peripheral clock domain. A bridge's per-member reset preserves
this board domain.

The sequencer acknowledges a request only after every affected block reports
assertion. A board or bridge reset replaces a running sequence and acknowledges
its request. The [watchdog](watchdog.md#what-a-watchdog-reset-keeps) lists the always-reset blocks.

## Register file

Add [register_file/component.toml](../source/core_tiles/common/register_file/component.toml)
to the core's dependencies. Match `REGISTER_COUNT`, `DATA_WIDTH`, `READ_PORTS`,
`WRITE_PORTS` and `ADDRESS_WIDTH` on the module and the interface. Each dimension
is positive. The address width defaults to `$clog2(REGISTER_COUNT)` with a
minimum of one bit. Use a wider address to carry raw instruction indices
into a smaller file, as RV32E does with five-bit indices and 16 registers.

Each read port returns data and an invalid flag combinationally. Use the flag
to recognize out-of-range addresses, which return zero. Enabled writes to
out-of-range addresses report `write_invalid`. On a rising edge, distinct
writable addresses accept writes together. If several enabled ports target
one address, the highest-numbered port wins.

Use `CONSTANT_MASK` to mark constant addresses. Pack one
`CONSTANT_VALUES` element per set bit, with element 0 for the lowest
address. With a zero mask the parameter has one unused element. The module
hardwires constants by default and ignores writes to them.

With one write port and `RESET_MODE = "none"`, set `INIT_RAM_CONSTANTS=1` to
initialize constants in write-protected slots in the same RAM as writable
registers. This lets all reads use the RAM lookup. When address zero contains
a constant zero, the RAM also supplies the zero result for invalid reads.

Set `BANKED_RAM=1` to keep the words in RAM with several write ports or with a
reset mode that clears. The file then holds one copy of its words for each
pair of a write port and a read port, and one flip-flop per register and write
port instead of one per stored bit. Reads, writes, constants, forwarding and
reset behave as in the default storage. Leave `INIT_RAM_CONSTANTS` clear,
because this mode already holds constants in RAM.

Leave `FORWARD_WRITES` clear to read stored data through the cycle. Set
it only when the concurrent write can be computed independently of that
read. A matching read then returns the winning write data before the edge.

| `RESET_MODE` | Writable registers |
| --- | --- |
| `"async"` (default) | Clear to zero when `n_rst` asserts low. |
| `"sync"` | Clear to zero on the first rising edge with `n_rst` low. |
| `"none"` | Start at configuration zero and accept writes independently of `n_rst`. |

Both clear modes suppress writes and forwarding while reset is asserted.
If the caller holds every `write_enable` low throughout reset, it can set
`WRITE_ENABLE_LOW_IN_RESET=1` to keep reset off the forwarding path.
Hold `n_rst` through a rising clock edge to clear storage in synchronous mode.
See the [interface](../source/core_tiles/common/register_file/rtl/register_file_if.vh)
for signal directions and write timing.

## Retirement report

Contracts: [datapath_report_if.vh](../source/contracts/interfaces/datapath_report_if.vh) and [record fields](../source/contracts/packages/datapath_report_pkg.vh).
Set the interface's positive `LANES` parameter to the producer's publication capacity.
A core declares its capacity as `RETIREMENT_LANES` in its `core_uarch_pkg`; a core whose
package omits that constant has a capacity of one lane.
The supplied SoC gives each hart its own report interface with `PRISM_RETIREMENT_LANES`
lanes, the core's `RETIREMENT_LANES`. In a tile array every hart's report has the largest
slot's lane count, and the generated slot adapter clears the lanes above a narrower slot's count.
The producer sets valid for each event it publishes, up to its capacity, and
clears unused lanes. A scalar producer publishes in lane zero. Observers use
the connected array's size.

The producer drives records without backpressure.
Consume valid lanes once after falling-edge nonblocking updates, in ascending lane/order sequence.
Within one cycle, a valid lane holds an older record than every higher valid lane.
`order` starts at zero and remains contiguous; reset clears valid and restarts numbering.
Hold each event through this sample. Base publishes at the rising-edge WB
commit or trap entry, Minor at the rising edge that ends the commit cycle, and
SERV and Singlecycle at the rising edge that ends the instruction.

```text
falling clk edge      F0       F1       F2       F3
retired[0].valid      0        1        0        1
retired[0].order      -        0        -        1
consumer sample       ^        ^        ^        ^
```

Publishing valid on another sample creates another event.
Initialize a record to zero before filling its instruction and effects.
Every retirement, including MRET, carries the instruction PC, encoding, next
PC, GPR effects and completed memory effects. The final retirement also carries
the halt marker when the harness requests it.
A 16-bit encoding occupies bits 15:0 of the encoding field, with the upper half zero.
Every trap entry consumes one order number. It sets `trap`, carries the
written `mepc` in `pc`, the written `mcause` in `cause`, and the handler
address in `pc_after`. Use the faulting instruction's encoding, or zero for
interrupts and fetch faults without an instruction. Zero all other effects.
The faulting instruction does not retire.
`rs1_value` and `rs2_value` hold the operands the instruction used, also on the
trap entry of a faulting instruction. A 16-bit instruction has the operands of the
32-bit instruction it expands to, so C.MV reports its source as `rs2_value`.
`make prove` reads the operands and the Spike comparison ignores them, so a producer
without them leaves them zero.
Memory lanes belong to the 32-bit word at `memory_address & ~3`; the address itself is the original byte address.
This differs from the fabric's 64-bit lane placement.
Hazard3 drives all report lanes to zero and declares `retirement_stream = false`.
A recorded store can still be queued or dirty in a data cache.

## Halted and flushed

`halted` signals a final stop; `flushed` acknowledges cleanup and drained instruction/data traffic.
The SoC completes when every tile has both asserted.
Hold terminal levels until reset.
A failed flush write does not establish clean RAM; see [memory errors](memory.md#memory-errors).

Program cases pass the `+FINISH_ON_WFI` plusarg. Under it, a core raises `halted`
at a WFI executed with `mie = 0`, the final stop of a test program; without it,
WFI waits for a wakeup. Every supplied core implements this stop.

## External RAM controller

A RAM slot that declares `prism_external_ram64_v1` takes the same blocking
64-bit beats as on-chip RAM. The board controller supplies `mem_clk` to the
bound SoC's CPU domain. It holds `mem_ready` low until its clock is stable and
the memory has calibrated. The board releases system resets on local clock
edges after readiness. The controller runs from the platform oscillator
`ref_clk` during this interval.

The SoC drives `mem_valid`, `mem_write`, `mem_address[31:0]`,
`mem_byte_enable[7:0]` and `mem_write_data[63:0]`. The address is an aligned
byte offset from RAM base. Lane zero carries the lowest-addressed byte.
Fetches use reads. The controller returns `mem_complete`, `mem_error` and
`mem_read_data[63:0]`. A rising edge with valid and complete ends one beat.
The requester holds its fields through that edge and may present an identical
beat next. An error qualifies a completion. Read data qualifies a successful
read completion.

A controller may complete a read from data it already holds, so completion
latency can differ from beat to beat. A read returns the bytes of every earlier
write on this port, including partial writes. All harts, write-backs and DMA
share the port.

A low `mem_n_rst` cancels the outstanding reply. The controller must preserve
storage, finish any write it has issued and suppress the cancelled completion.
The board button, bridge restart and watchdog reset leave calibration and
refresh running. The adapter's `cold_n_rst` serves controller startup. External
RAM receives its application through ordinary stores from the boot service.
Simulation fixtures that preload or inspect RAM must use their external
storage model.
