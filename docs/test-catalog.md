# Find a test bench

Use this lookup to find the bench that checks a module, the manifest that runs it and the guide that explains it.

Each bench is named `<module>_tb.sv` after the module it tests. A module bench
tests that one module. An integration bench, such as `core_tile_tb`, `system_tb`
or `prism_system_tb`, tests an assembled core tile, SoC or system through its top
module, so its cases also exercise the modules inside it. The "Run with" column
names the manifest to pass to `make sim`; `make sim configs/duo.toml` also runs the
benches of every component that SoC installs.
[Simulation modes](build-system.md#simulation-modes) describes what each kind of manifest runs,
and the [glossary](glossary.md) defines Prism's terms.

To run one bench by itself, add its name:

```sh
make sim configs/duo.toml BENCH=ram_tb
```

To run a part's benches with the SoC cases tagged with it, use
[`COVERS`](verification.md#2-test-the-part-you-changed).

A bench with an adjacent `<bench>.toml` [case table](manifests.md#bench) runs every
applicable case, and `CASE` runs one case by name. A
[bench description](verification.md#change-a-case) sets other parameter values.

## Formal checks

Pass the cache manifest to `make prove` for these tasks. The
[cache proof](verification.md#prove-data-cache-snoop-responses) gives
the command and the fixture's limits.

| Task | Check |
| --- | --- |
| `bmc` | Snoop responses and data, invalidation, queued stores, writeback and notification in the single-cache fixture |
| `cover` | Dirty read and invalidation, waiting refill, queued store, granted lock, queued store under a lock, lookup after invalidation, dirty writeback and clean completion |
| `pair_cover` | Two caches on the snooping fabric reach a dirty supplier with assertions enabled along the witness |

## Core tiles

Each core's `core_tile_tb.toml` runs the directed cases with terminal WFI and the
shared [masked-WFI case](../source/contracts/interfaces/core_tile_tb_masked_wfi.svh)
with ordinary WFI. The directed cases of Base and Singlecycle include one shared
[compressed-fetch case](../source/contracts/interfaces/core_tile_tb_compressed_fetch.svh),
which runs when the tile's ISA has [C](configuration.md#compressed-instructions).
The Base and Singlecycle `datapath_tb.toml` and
`core_tile_tb.toml` also include the program cases
of [`verification/program_cases.toml`](../verification/program_cases.toml), which
start each program at the SoC RAM base and [compare it with Spike](verification.md#how-the-spike-comparison-works) on one [hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts).
The suite runs these benches with each distinct tile alone, so a tile array runs
these cases too. The `assembly`, `lrsc`, `amo` and `stress` names end with a program, as in
`assembly_lat7/test_alu_fwd` and `stress_lat2/seed00`:

| Case | Programs | Applies when |
| --- | --- | --- |
| `assembly_lat2`, `_lat7` | `verification/programs/single_core` and `verification/programs/hart_tile` except LR/SC and AMO, at RAM latencies 2 and 7 | The core publishes retirement records |
| `lrsc_lat2`, `_lat7` | The four LR/SC programs, including faults outside installed RAM | The same, with Zalrsc |
| `amo_lat2`, `_lat7` | `amo_outside_ram.asm`: AMO faults outside installed RAM | The same, with Zaamo |
| `rv32m_div_lat2`, `_lat7` | `verification/programs/rv32m_div.S` | The same, with I and M |
| `zmmul_lat2`, `_lat7` | `verification/programs/zmmul.S` | The same, with I and Zmmul |
| `stress_lat2`, `_lat7` | Eight 256-instruction stress programs, `seed00` to `seed07` | The core publishes retirement records |

These program cases use a compiler target with Zicsr for their CSR instructions.

| Bench | Checks | Run with | Guide |
| --- | --- | --- | --- |
| `source/core_tiles/base/tb/units/amo_alu_tb.sv` | AMO add, logic, signed and unsigned minimum and maximum | `source/core_tiles/base/core.toml` | [Base atomics](cores.md#how-base-executes-atomics) |
| `source/core_tiles/base/tb/units/branch_control_tb.sv` | Branch comparisons, jump actions, mismatch encodings | `source/core_tiles/base/core.toml` | [Base core](cores.md#modify-the-base-core) |
| `source/core_tiles/base/tb/units/branch_pred_tb.sv` | Predictor targets, training delay, saturation, aliasing | `source/core_tiles/base/core.toml` | [Branch prediction](cores.md#branch-prediction) |
| `source/core_tiles/base/tb/units/control_tb.sv` | Decode controls, malformed encodings, I/E operands, A encodings, IF source predecode | `source/core_tiles/base/core.toml` | [Test decode](cores.md#2-test-decode-and-execution) |
| `source/core_tiles/base/tb/units/csr_file_tb.sv` | MISA, counters, interrupt eligibility, MWBERR, MSTATUS order | `source/core_tiles/base/core.toml` | [CSRs](cores.md#csrs) |
| `source/core_tiles/base/tb/units/datapath_reporter_tb.sv` | Retirement records, SC and AMO accesses, subword lanes, discarded EX/MEM occupants, trap entry, terminal WFI | `source/core_tiles/base/core.toml` | [Retirement report](interfaces.md#retirement-report) |
| `source/core_tiles/base/tb/units/divider_tb.sv` | Division results and latency for `DIV_BITS` | `source/core_tiles/base/core.toml` | [Divider iterations](configuration.md#set-divider-iterations-and-amo-latency) |
| `source/core_tiles/base/tb/units/forwarding_tb.sv` | Operand forwarding priority | `source/core_tiles/base/core.toml` | [Base core](cores.md#how-base-executes-an-instruction) |
| `source/core_tiles/base/tb/units/hazard_tb.sv` | Load-use stall and bubble | `source/core_tiles/base/core.toml` | [Base core](cores.md#how-base-executes-an-instruction) |
| `source/core_tiles/base/tb/units/multiplier_tb.sv` | Product halves and capture latency | `source/core_tiles/base/core.toml` | [Multiply and divide](cores.md#multiply-and-divide) |
| `source/core_tiles/base/tb/units/pipeline_register_tb.sv` | Load, hold, invalidate and reset of a stage register | `source/core_tiles/base/core.toml` | [Base core](cores.md#how-base-executes-an-instruction) |
| `source/core_tiles/base/tb/pipeline/datapath_tb.sv` | Non-blocking FENCE, traps, interrupts, WFI, M extension, CSR ordering, C sequencing and fetch faults | `source/core_tiles/base/core.toml` | [Test decode](cores.md#2-test-decode-and-execution) |
| `source/core_tiles/base/tb/pipeline/core_tile_tb.sv` | FENCE.I, memory faults, MMIO byte lanes and read effects, timer IRQ, WFI, C fetch | `source/core_tiles/base/core.toml` | [Execute through the tile](cores.md#3-execute-nor-through-the-tile) |
| `source/core_tiles/common/compressed_control/tb/compressed_control_tb.sv` | Every 16-bit parcel against its expansion, under I and E | `source/core_tiles/common/compressed_control/component.toml` or a Base, Singlecycle or Minor SoC | [Compressed instructions](configuration.md#compressed-instructions) |
| `source/core_tiles/common/register_file/tb/register_file_tb.sv` | I/E and generic geometries, flip-flop, RAM and banked RAM storage, collisions, invalid indices, constants, reset | `source/core_tiles/common/register_file/component.toml` or a Base, Singlecycle or Minor SoC | [Register file](interfaces.md#register-file) |
| `source/core_tiles/common/reservation_set/tb/reservation_set_tb.sv` | LR/SC reservation set sizes, lookup invalidation | `source/core_tiles/common/reservation_set/component.toml` or a Base or Singlecycle SoC | [Atomics](configuration.md#atomic-instructions) |
| `source/core_tiles/singlecycle/tb/branch_control_tb.sv` | Exhaustive branch condition combinations across `funct3` | `source/core_tiles/singlecycle/core.toml` | [Choose a core](cores.md#choose-a-core) |
| `source/core_tiles/singlecycle/tb/control_tb.sv` | Operand decode, atomic encodings, 16-bit rejection without C | `source/core_tiles/singlecycle/core.toml` | [Atomics](configuration.md#atomic-instructions) |
| `source/core_tiles/singlecycle/tb/csr_file_tb.sv` | MISA integer base bit | `source/core_tiles/singlecycle/core.toml` | [Choose I or E](configuration.md#choose-i-or-e) |
| `source/core_tiles/singlecycle/tb/datapath_tb.sv` | Traps, atomics with modeled DMA writes during SC and AMO, C sequencing, counter order | `source/core_tiles/singlecycle/core.toml` | [Choose a core](cores.md#choose-a-core) |
| `source/core_tiles/singlecycle/tb/core_tile_tb.sv` | Interrupts, rate, memory, FENCE.I, cache faults, atomics with modeled DMA, C fetch | `source/core_tiles/singlecycle/core.toml` | [Choose a core](cores.md#choose-a-core) |
| `source/core_tiles/singlecycle/checks/core_synthesis_top_tb.sv` | `atomics` case: LR/SC, AMOs and atomic traps through the flat core boundary | A Singlecycle SoC with A, this bench's path as `BENCH`, `CASE=atomics` | [Singlecycle atomics](cores.md#how-singlecycle-executes-atomics) |
| `source/core_tiles/hazard3/tb/core_tile_tb.sv` | Masked WFI with selected caches | `source/core_tiles/hazard3/core.toml` | [Hazard3 connection](hazard3.md#2-test-the-connection) |
| `source/core_tiles/hazard3/tb/ahb_to_blocking_tb.sv` | AHB phases, byte lanes, LR/SC, exclusives outside installed RAM, errors, backpressure, line locks, the lock hold after LR and snoop invalidation of the reservation | `source/core_tiles/hazard3/core.toml` | [Hazard3 connection](hazard3.md#2-test-the-connection) |
| `source/core_tiles/minor/tb/frontend/frontend_tb.sv` | Fetch, line waits, fetch faults, predicted and redirected streams, credit and hold against a reference interpreter | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/frontend/uop_decoder_tb.sv` | Micro-op fields of every RV32IMC, Zicsr, Zifencei and privileged encoding class; reserved encodings and fetch faults | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/frontend/branch_predictor_tb.sv` | Predictions against a gem5 predictor model, RAS undo, training and record limits | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/frontend/fetch1_tb.sv` | Line requests up to the fetch limit, stale responses after execute redirects and predictions, hold, fetch faults, sequence-number wrap | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/frontend/fetch2_tb.sv` | 16- and 32-bit extraction across lines, input-buffer credit, taken predictions, fault mtval, stream changes, against a gem5 Fetch2 model | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/frontend/decode_tb.sv` | Group packing across empty lanes, input-buffer credit, lane index held under backpressure, against a gem5 Decode model | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/execute/execute_tb.sv` | Issue, commit, early memory issue, tag reuse, redirects past a busy unit, traps, interrupts, WFI and fences with models of the front end, memory unit and system unit | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/execute/fu_pipeline_tb.sv` | Functional-unit pipeline insertion and stall timing for six latency pairs | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/execute/operand_queue_tb.sv` | Operand capture from result buses, bypass, overtaking, pop and flush | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/execute/scoreboard_tb.sv` | Register return cycles, unpredictable results and issue eligibility | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/units/int_unit_tb.sv` | ALU operations and branch resolution with waiting operands | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/units/mul_unit_tb.sv` | Product halves over multiplier stage counts | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/units/div_unit_tb.sv` | Quotients and remainders, division by zero and overflow, over quotient bits per cycle | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/memory/lsq_tb.sv` | Load/store queues, forwarding, store buffer, device accesses, deferred cache misses, squashed accesses and commit-order timing | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/system/csr_file_tb.sv` | CSR reset values and WARL rules, counters with several retirements per cycle, trap entry, MRET, MWBERR | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/system/system_unit_tb.sv` | Interrupt selection, WFI, FENCE and FENCE.I sequences, terminal stop | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/observation/retirement_reporter_tb.sv` | Retirement record lanes, order numbers, normalization and halt | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/datapath_tb.sv` | Datapath on icache_if and dcache_if models: instruction and data latencies from 0 to 5 cycles, held misses, reset with instructions in flight, faults on each port and on a wrong path, redirects with a lookup outstanding, terminal halt and flushed, interrupts during held accesses and behind a divide, interrupt priority; Spike-compared programs | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/minor/tb/core_tile_tb.sv` | Shared masked-WFI and C-fetch cases; interrupts swept across device accesses, MIE changes, MRET, WFI, FENCE and FENCE.I; dual retirement with counter CSRs and traps; terminal WFI with queued fetches; Spike-compared programs | `source/core_tiles/minor/core.toml` | [Use Minor](minor.md) |
| `source/core_tiles/hazard3/tb/cache_adapter_tb.sv` | Adapter contract, fence readiness, cache maintenance, bus snoops clearing the reservation and exclusives under the bus line lock | `source/core_tiles/hazard3/core.toml` | [Hazard3 connection](hazard3.md#2-test-the-connection) |
| `source/core_tiles/serv/tb/core_tile_tb.sv` | Synchronous traps, interrupts, CSRs and WFI, counters, every CSR address, fences without traps, programs against Spike | `source/core_tiles/serv/core.toml` | [SERV connection](serv.md#2-test-the-connection) |

Hazard3's two adapter benches run on their own with the uncached transports and
compile no upstream RTL. Its `core_tile_tb` prints `SKIP` until the
[pinned source](hazard3.md#1-install-the-pinned-source) is installed, as does SERV's
until [its source](serv.md#1-install-the-pinned-source) is.

## Caches and fabrics

A cache manifest's `test_tile` key supplies the tile its benches run in.

| Bench | Checks | Run with | Guide |
| --- | --- | --- | --- |
| `source/caches/replacement/tb/cache_replacement_tb.sv` | True LRU, tree shapes, FIFO, seeded random, invalid ways and parallel lookups | `source/caches/replacement/component.toml` | [Replacement order](memory.md#replacement-order) |
| `source/caches/instruction/tb/icache_tb.sv` | Hits, faults, deferred lookups, invalidation, reset; sets, ways and line sizes | `source/caches/instruction/component.toml` | [Change caches](configuration.md#change-caches) |
| `source/caches/live_data/tb/dcache_tb.sv` | Sets, ways, line sizes, replacement, dirty evictions, MMIO, errors, locks, snoops, clean and halt | `source/caches/live_data/component.toml` | [Change caches](configuration.md#change-caches) |
| `source/caches/nonblocking_data/tb/nonblocking_cache_tb.sv` | Two IDs, hits during refill and just after install, merged misses, write buffers, MMIO and faults | `source/caches/nonblocking_data/component.toml` | [Nonblocking data cache](memory.md#nonblocking-data-cache) |
| `source/caches/nonblocking_data/tb/nonblocking_data_tb.sv` | Posted stores, deferred accesses, peer transfers, locks, dirty eviction and clean | `source/caches/nonblocking_data/component.toml` | [Nonblocking data cache](memory.md#nonblocking-data-cache) |
| `source/caches/probed_data/tb/dcache_tb.sv` | Cache geometry, queued stores, dirty peer refills and evictions, masked reads, clock crossings, errors, MMIO and MSI/MESI locks | `source/caches/probed_data/component.toml` | [Caches and visibility](memory.md#caches-and-visibility) |
| `source/caches/store_queue/tb/store_queue_tb.sv` | FIFO order, byte overlap and youngest-store forwarding through the final RV32 word | `source/caches/store_queue/component.toml` | [Store queue](memory.md#store-queue) |
| `source/caches/uncached/tb/uncached_instruction_tb.sv` | Uncached fetch completion, redirects, faults, reset; the direct connection for a hart that holds each lookup | `source/caches/uncached/component.toml` | [Change caches](configuration.md#change-caches) |
| `source/caches/uncached/tb/uncached_data_tb.sv` | Uncached load/store lanes, faults, clean and halt; the direct connection with data in byte lanes | `source/caches/uncached/component.toml` | [Change caches](configuration.md#change-caches) |
| `source/memory_fabrics/direct/tb/cache_fabric_tb.sv` | Data priority, fetch ownership, errors, reset; snooped master beats, dirty drains, line atomicity, paced write-backs, fairness, locks and upgrades | `source/memory_fabrics/direct/fabric.toml` | [Change the fabric](configuration.md#3-change-the-tile-count-or-fabric) |
| `source/memory_fabrics/atomic_snoop/tb/atomic_snoop_bus_tb.sv` | Snooped and master beats, stages, paced write-backs, line locks and handoffs, holder diagnostics | `source/memory_fabrics/atomic_snoop/fabric.toml` | [Bus masters and coherence](memory.md#bus-masters-and-cache-coherence) |

## SoC building blocks

| Bench | Checks | Run with | Guide |
| --- | --- | --- | --- |
| `source/memory_primitives/lut_ram/tb/lut_ram_tb.sv` | Same-cycle reads, old word on the write edge, initial words, 1 to 4 read ports, widths and depths | `source/memory_primitives/lut_ram/component.toml` | [Memories in RTL](memory.md#use-a-memory-in-your-rtl) |
| `source/memory_primitives/block_ram/tb/block_ram_tb.sv` | Clocked reads, held outputs, write lanes, old word on the write edge, image loading | `source/memory_primitives/block_ram/component.toml` | [Memories in RTL](memory.md#use-a-memory-in-your-rtl) |
| `source/memory_primitives/block_rom/tb/block_rom_tb.sv` | Clocked reads, held output, image, fill and first word | `source/memory_primitives/block_rom/component.toml` | [Memories in RTL](memory.md#use-a-memory-in-your-rtl) |
| `source/soc/memory/tb/ram_tb.sv` | Storage, transactions, latency, full-range debug loading | `source/soc/memory/bram.toml` | [RAM and ROM](memory.md#ram-and-rom) |
| `source/soc/memory/ddr/tb/ddr_ram_tb.sv` | Blocking RAM beats, errors and reset | `source/soc/memory/ddr/component.toml` | [External RAM controller](interfaces.md#external-ram-controller) |
| `source/soc/memory/tb/boot_rom_tb.sv` | Capture latency, adjacent reads, last ROM beat | `source/soc/memory/rom.toml` | [RAM and ROM](memory.md#ram-and-rom) |
| `source/soc/buses/tb/address_decode_tb.sv` | Region edges and capacity limits | `source/soc/buses/blocking.toml` | [Memory map rules](memory.md#memory-map-rules) |
| `source/soc/buses/tb/system_bus_tb.sv` | Routing, target isolation, exactly-once MMIO and same-edge RAM/ROM | `source/soc/buses/blocking.toml` | [System bus](interfaces.md#system-bus-and-targets) |
| `source/soc/buses/tb/mmio_decode_bus_tb.sv` | Decode holes, registered responses, exactly-once writes | `source/soc/buses/mmio.toml` | [MMIO](interfaces.md#mmio-and-clock-crossing) |
| `source/soc/buses/tb/mmio_cdc_tb.sv` | MMIO crossing at three clock ratios and a stopped clock | `source/soc/component.toml` | [MMIO](interfaces.md#mmio-and-clock-crossing) |
| `source/soc/buses/tb/tile_fabric_cdc_tb.sv` | Tile clock crossing at seven clock ratios, with and without the coherence sideband and fabric stages: beats, refills, write-backs, snoops, locks and reset, plus a queued grant behind a refill and lock cancellations at a 1:20 tile-to-fabric period ratio | `source/soc/component.toml` | [Tile clock crossing](interfaces.md#tile-clock-crossing) |
| `source/soc/buses/tb/mmio_register_tb.sv` | Same-clock MMIO register stage: waits, consecutive accesses, errors, reset | `source/soc/component.toml` | [MMIO](interfaces.md#mmio-and-clock-crossing) |
| `source/soc/buses/tb/mmio_exempt_adapter_tb.sv` | Reset-exempt MMIO transport | `source/soc/component.toml` | [Reset exemptions](memory.md#watchdog-reset-exemptions) |
| `testbench/soc/soc_reset_leaf_tb.sv` | Per-block reset: asynchronous assertion, third-edge release, witnesses | `source/soc/component.toml` | [Clocks and reset](interfaces.md#clocks-and-reset) |
| `testbench/soc/soc_reset_controller_tb.sv` | Reset sequencer: minimum hold, witnesses, EXEMPT snapshot, ordered release, several tile clock domains and a stopped tile clock | `source/soc/component.toml` | [SoC reset sources](interfaces.md#soc-reset-sources) |
| `testbench/common/mmio_device_model_tb.sv` | The `system_tb` MMIO device model's register effects | `source/soc/component.toml` | [MMIO](interfaces.md#mmio-and-clock-crossing) |
| `testbench/soc/soc_peripherals_tb.sv` | Generated peripheral bank: clock crossing, routes, interrupts, DMA reset | Your SoC manifest | [SoC cases](#soc-cases) |
| `testbench/soc/system_tb.sv` | Complete SoC: boot, programs, applications, peripherals | Your SoC manifest | [SoC cases](#soc-cases) |

`ram_tb`, `boot_rom_tb` and `address_decode_tb` run a second case at the
[alternate capacity map](../testbench/soc/capacity_memory.toml): 96 KiB of RAM
and 6 KiB of ROM, sizes that are not powers of two. `ram_tb` also runs at RAM
latencies 1, 2, 15 and 16 beside its default of 7. A SoC suite that installs these
components runs the same cases.

## Peripherals

| Bench | Checks | Run with | Guide |
| --- | --- | --- | --- |
| `source/soc/peripherals/timer/tb/timer_tb.sv` | Counting, byte writes, interrupt level, two bases | `source/soc/peripherals/timer/component.toml` | [Timer](peripherals.md#timer) |
| `source/soc/peripherals/interrupt_controller/tb/irq_controller_tb.sv` | MSIP, claims, priorities, nested service | `source/soc/peripherals/interrupt_controller/component.toml` | [Interrupt controller](peripherals.md#interrupt-controller) |
| `source/soc/peripherals/gpio/tb/gpio_tb.sv` | Registers, SET/CLEAR/TOGGLE, edge interrupts with and without input synchronizers, errors, reset | `source/soc/peripherals/gpio/component.toml` | [GPIO](peripherals.md#gpio) |
| `source/soc/peripherals/uart/tb/uart_tb.sv` | Loopback, errors, IRQs, DMA request levels | `source/soc/peripherals/uart/component.toml` | [UART](peripherals.md#uart) |
| `source/soc/peripherals/spi/tb/spi_tb.sv` | Frames and QSPI segments at two bases, DMA request levels | `source/soc/peripherals/spi/component.toml` | [SPI](peripherals.md#spi) |
| `source/soc/peripherals/pwm/tb/pwm_tb.sv` | Channels, periods, group commits, two bases | `source/soc/peripherals/pwm/component.toml` | [PWM](peripherals.md#pwm) |
| `source/soc/peripherals/i2c/tb/i2c_tb.sv` | Bus timing, ACK/NACK, timeouts, recovery, COMMAND.LOAD and DMA request levels | `source/soc/peripherals/i2c/component.toml` | [I2C](i2c.md#test-it) |
| `source/soc/peripherals/watchdog/tb/watchdog_tb.sv` | Feed, expiry, reset request, EXEMPT words | `source/soc/peripherals/watchdog/component.toml` | [Watchdog](watchdog.md#test-it) |
| `source/soc/peripherals/adc/tb/adc_tb.sv` | Sample slots, channel IDs, IRQ masking, DMA request level | `source/soc/peripherals/adc/component.toml` | [ADC](adc.md#test-it) |
| `source/soc/peripherals/dma/tb/dma_tb.sv` | Registers, transfers, pacing, channels, errors, REPEAT passes and rings | `source/soc/peripherals/dma/component.toml` | [DMA](dma.md#test-it) |
| `source/soc/peripherals/rayflex/tb/rayflex_tb.sv` | Registers, random boxes and triangles against a reference model, batch masks and issue rate, port use, errors, stop and restart, reset | `source/soc/peripherals/rayflex/component.toml` | [RayFlex](rayflex.md#test-it) |
| `source/platform/nexys_video/adc/tb/nexys_video_adc_tb.sv` | XADC adapter at dividers 2, 4 and 255 | `source/platform/nexys_video/adc/component.toml` | [ADC](adc.md#test-it) |
| `source/platform/nexys_video/mig/tb/nexys_video_mig_tb.sv` | Burst reuse, read-ahead, byte masks, address errors, reset and calibration loss | `source/platform/nexys_video/mig/component.toml` | [DDR3 on the Nexys Video](fpga.md#use-ddr3-on-the-nexys-video) |
| `source/platform/nexys_video/litedram/tb/litedram_port_tb.sv` | Burst reuse, byte masks, Wishbone errors, backpressure and reset | `source/platform/nexys_video/litedram/component.toml` | [LiteDRAM](../source/platform/nexys_video/litedram/README.md#test-the-board-adapter-in-verilator) |

The SPI and I2C suites also compile their
[C examples](manifests.md#shared-component-keys), which need the RISC-V GCC.

## Systems and boards

| Bench | Checks | Run with | Guide |
| --- | --- | --- | --- |
| `source/system/uart_bridge/tb/prism_uart_bridge_tb.sv` | Bridge packets, broadcast, restart, faults and five-target return arbitration across wrap and reset | `source/system/uart_bridge/component.toml` | [Bridge protocol](uart_upload.md#bridge-protocol) |
| `testbench/system/prism_system_tb.sv` | Several SoCs: private memories, GPIO, uploads, bridge | Your system manifest | [System cases](#system-cases) |
| `testbench/system/prism_system_fpga_tb.sv` | Board clocks, reset release and pads; needs Vivado | `source/platform/nexys_video/platform.toml`, whole suite only | [Board pins](fpga.md#4-connect-signals-to-board-pins) |

## Gate-level benches

`make gls` uses the simulation suite's case names. The `datapath_tb` and
`core_tile_tb` netlist views need a scalar SoC such as `configs/base.toml`;
the `system_tb` view (`synthesis_top_tb`) runs on both scalar SoCs and
[tile arrays](glossary.md) such as `configs/duo.toml`. Each program view below
runs the same program on RTL and on the netlist. Cases without a view print
`SKIP` with a reason. See [Compare a netlist with RTL](verification.md#8-compare-a-netlist-with-rtl).

| Simulation bench | Gate-level bench | Checks | Run with |
| --- | --- | --- | --- |
| `datapath_tb` | Core's `core_synthesis_top_tb` | Core requests and final memory | `make gls configs/base.toml BENCH=datapath_tb NETLIST=functional PLATFORM=nexys_video` |
| `core_tile_tb` | `tile_synthesis_top_tb` | Tile requests and final memory | `make gls configs/base.toml BENCH=core_tile_tb NETLIST=routed PLATFORM=nexys_video` |
| `system_tb` | `synthesis_top_tb` | SoC trace and full RAM readback | `make gls configs/duo.toml BENCH=system_tb CASE=multihart_memory NETLIST=functional PLATFORM=nexys_video` |

## SoC cases

`make sim configs/duo.toml` runs each case whose `when` conditions match that SoC
and leaves out the others; add `CASE=<name>` to run one. The cases live
in [`system_tb.toml`](../testbench/soc/system_tb.toml) and
[`soc_peripherals_tb.toml`](../testbench/soc/soc_peripherals_tb.toml), and
[Change a case](verification.md#change-a-case) explains how a case finds its devices.
The "Applies when" column summarizes each case's `when` conditions. Names such as
`trap_state_probe` are [core capabilities](manifests.md#core-capabilities) or data-cache
capabilities that every tile must declare.
"Controller" means the installed interrupt controller.
The suite of `configs/duo.toml` leaves out cases that need one hart.
`configs/base.toml` runs such a case when the rest of its row also holds; some
cases need more hardware, such as a second GPIO bank, or another core.
The `store_queue` case needs at least 64 KiB of RAM for its image and stack.
In a name, `<1,3>` lists the values to choose from, as in `dma_workload_ram1_async0`,
and `<program>` is a program's file name without its extension, as in `trap_ecall_lat1`.
A `_tile_clocks` case repeats its base case with tiles on their own clocks through
[tile clock crossings](interfaces.md#tile-clock-crossing), slower than, faster than
and equal to the fabric clock. It also needs `tile_clocks`, the fabric and assembly
support for those crossings, and at most four harts.

| Case | Checks | Applies when |
| --- | --- | --- |
| `directed` | Address decode and ROM execution | Fabric without coherence |
| `directed_array`, `_tile_clocks` | Fetch progress on every hart; retirement progress on each hart with retirement records | Coherent fabric |
| `performance_profile` | [Cycle accounting](verification.md#profile-stalls-and-compare-runs) across harts during memory accesses, fences and redirects | Each core has `performance_profile`, Zicsr and Zifencei. Timer and at least 1 KiB of RAM |
| `boot`, `fpga` | ROM-to-RAM boot images and signatures; `fpga` repeats boot after a board reset | One hart, at least 4120 bytes of RAM |
| `peripheral_<device>` | ADC, DMA, I2C, PWM, SPI (including quad-SPI) or watchdog through the SoC | That device and the controller, with the device's interrupt. I2C needs separate SCL and SDA inputs |
| `peripheral_gpio` | Two GPIO banks through the SoC | GPIO A and GPIO B with separate inputs |
| `peripheral_gpio_single` | One GPIO bank's registers and RAM routing | GPIO A |
| `watchdog_exempt` | Retained devices across watchdog reset, 25- and 100-MHz CPU clocks | Watchdog and UART with their interrupts, GPIO A, timer, controller and a reset source; EXEMPT bits for GPIO A, UART and timer |
| `watchdog_restart`, `_tile_clocks`, `_device_clock` | Three restarts of an uploaded application. `_tile_clocks` runs the tile at four times the fabric clock. `_device_clock` runs the DMA at 33 MHz | One hart, boot service, controller, watchdog, GPIO A, reset source, UART with an EXEMPT bit |
| `coherent_parallel` | Six parallel kernels in `benchmarks/parallel.c`, [booted in Spike](verification.md#compare-several-harts-with-spike) on tiles with retirement records | Coherent workload requirements below, 1–4 harts |
| `coherent_litmus`, `_tile_clocks` | [RVWMO litmus suite](verification.md#rvwmo-litmus-suite); `coherent_litmus` boots in Spike on tiles with retirement records | Coherent workload requirements, 1–4 harts. Tests needing more harts print `SKIP` |
| `coherent_atomics`, `_ram1_async0`, `_tile_clocks` | [Atomics across harts](verification.md#atomics-across-harts); `_ram1_async0` at RAM latency 1 with the peripherals on the CPU clock; `coherent_atomics` and `_tile_clocks` boot in Spike on tiles with retirement records | Coherent workload requirements, A and `shared_memory_atomics`, 1–4 harts |
| `coherent_handoff` | [Shared reads and partial writes](verification.md#uncached-tiles) | Coherent workload requirements, 2 harts |
| `dma_workload_ram<1,3>_async<0,1>`, `dma_workload_device_clock_<15015,3700>_async<0,1>`, `dma_workload_tile_clocks` | [DMA program](dma.md#test-it) at two RAM latencies and two clock modes; `_device_clock` runs the DMA alone at 33 or 135 MHz | Coherent workload requirements, 1–2 harts, DMA with its interrupt, UART RX and TX request routes |
| `uart_loader_25`, `_50` | Serial upload with 25- and 50-MHz CPU clocks | Boot service, UART, controller |
| `boot_hart` | Hart 0 handoff and secondary parking | One hart with `boot_hart_probe`, boot service, UART, GPIO A output, controller |
| `application_interrupts` | Timer, GPIO A, UART and SPI handlers called through the boot service | One hart without Xh3irq; boot service, timer, GPIO A, UART, SPI and controller, with their interrupts |
| `application_interrupts_hazard3` | The same handlers with Xh3irq | One hart with Xh3irq; the same devices |
| `hazard3_native` | MISA, AMOs and reservations in a ROM-loaded application; atomic faults outside installed RAM | No retirement records; I, M, A, C and Zicsr; boot service, UART, controller |
| `application_wfi` | Timer wake from WFI | One hart with `validated_timer_wfi_resume`, boot service, timer interrupt, UART, controller |
| `dma_application` | [DMA](dma.md#test-it) over dirty and cached lines, a REPEAT pass and UART-paced output | Boot service, UART, controller, DMA, UART TX request route |
| `code_visibility` | Uploaded code visible to fetch | Boot service, UART, controller |
| `rv32e_runtime` | E runtime startup and interrupts | One hart with E, boot service, timer interrupt, GPIO A, UART, controller |
| `cache_fixtures/<program>` | Cacheable RAM against Spike | One hart with retirement records. Minimum RAM includes alignment padding for any supported base. `cache_smoke` needs 1032 bytes, `dirty_eviction` 1288, `final_set_flush` 1264 and `subword_eviction` 4488 |
| `unchecked_memory` | `mcycle` replay and the final-RAM mask for `.unchecked` | One hart with Zicsr and retirement records |
| `trap_replay` | ECALL and software-interrupt entry, cycle reads and MMIO against Spike | One hart with I, Zicsr and retirement records; controller |
| `interrupt_schedule_lat<2,7>_seed<1,17,103>`, `interrupt_schedule_tile_clocks` | [Seeded interrupt entry and return](verification.md#check-scheduled-machine-interrupts), exactly-once service and priority | One hart with I, Zicsr and retirement records, GPIO A and B with separate inputs and interrupts, timer interrupt, controller, at least 2 KiB of RAM |
| `multihart_memory`, `_tile_clocks` | Partial sums, completion flags and total against Spike on every hart | Two or more harts with I, M and Zicsr; `_tile_clocks` needs tile clocks and at most four harts |
| `multihart_litmus` | [Litmus suite](verification.md#compare-several-harts-with-spike) against Spike and the memory model, 32 iterations per test | Two to four harts with I, Zicsr and retirement records; coherent fabric, at least 64 KiB of RAM |
| `multihart_atomics` | Atomics program against Spike and the memory model | Two to four harts with A, `shared_memory_atomics` and retirement records; coherent fabric, at least 64 KiB of RAM |
| `store_queue` | Retirement records and final RAM against Spike | One hart with I, Zicsr, Zifencei and retirement records. Data cache with `store_queue`. |
| `store_queue_fault` | Store and load faults against Spike | One hart with I, Zicsr and retirement records. Data cache with `allocates_lines = false` and at most 128 KiB of RAM. |
| `trap_<program>_lat1`, `_lat7` | [Base trap programs](../verification/programs/base/traps/README.md) at RAM latencies 1 and 7 | One hart with `trap_state_probe`, I and retirement records; `instruction_misaligned` needs no C; `c_handler` also needs the boot service |
| `trap_stream/<program>`, `trap_stream_no_compressed` | Raw RAM-start trap programs against Spike | One hart with `validated_trap_programs`, I and retirement records. The fixture enables Zicsr in assembly. `trap_stream_no_compressed` needs no C. |
| `program_no_multiply/<program>` | Loads and stores of every size against Spike | One hart with retirement records, without M; at least 4120 bytes of RAM |
| `instruction_access_fault` | Fault CSRs for a peripheral PC and the first address past RAM | One hart with `validated_instruction_fault_isolation`; fabric without coherence |
| `integration` | Each UART, GPIO, timer and controller across eight clock trials. Only the routed timer drives the machine interrupt | Always |
| `gpio_routes` | GPIO pins and interrupt claims for one or two banks with shared or separate inputs | GPIO A with its interrupt, controller |
| `peripheral_irq` | GPIO, UART, SPI and timer interrupts at the peripheral bank | GPIO A, UART, SPI, timer and controller, each with its interrupt |
| `dma_reset_direct`, `_crossed` | DMA master reset during reads and writes | DMA with its interrupt, watchdog, controller, reset source |

The coherent workloads require a coherent fabric, the boot service, a UART, the
interrupt controller, a Zicsr compiler target and at least 64 KiB of RAM. A hart
with retirement records must also retire instructions and report its terminal
WFI. The SoC's halt covers a hart without retirement records.

## System cases

[`make sim` on a system manifest](verification.md#5-test-your-system-manifest)
runs each `prism_system_tb` case that matches the system. Each SoC's own checks
come from `make sim` on its SoC manifest.
A system that matches none, such as `configs/system.toml`, runs `reset`.
A case finishes with `PASS prism_system_tb CASE=<case>` after all of its checks pass.

| Case | Checks | Tracked system manifest |
| --- | --- | --- |
| `composition` | Private ROM/RAM, shared GPIO input, outputs and reset | `verification/configs/system_composition.toml` |
| `uart` | Independent uploads through two boot-service UARTs | `verification/configs/system_uart.toml` |
| `bridge` | Broadcast upload, selected restart, warm retention | `verification/configs/system_uart_bridge.toml` |
| `reset` | Aggregate halt outputs while every domain is in reset | `configs/system.toml` |

The bridge case builds its restart program with the first target's compiler
profile, which must include Zicsr. Both targets run one image, so they need
the same hart count, stack size per hart, ROM and RAM ranges, and boot-service UART address.
The bench checks the second word of each ROM against that target's boot service.
Independent UART uploads build a separate image for each target.

`system_composition.toml` holds three SoCs, including a relocated Hazard3 SoC.
The platform suite runs `prism_system_fpga_tb` on
`verification/configs/system_board_raw.toml` and `system_board_six.toml`.

## Runners

A runner is a Python script that a component declares in `[[test_runners]]` for a
check that needs another tool. The suite runs it after the component's benches.
A missing optional tool prints `SKIP`; a missing required tool stops the run.

| Runner | Checks | Declared in | Needs |
| --- | --- | --- | --- |
| `scripts/run_board_bench.py` | `prism_system_fpga_tb` on two board systems | `source/platform/nexys_video/platform.toml` | Verilator, Vivado |
| `verification/check_system_netlist.py` | Ports, clock periods and storage primitives of the synthesized UART-bridge system | `source/platform/nexys_video/platform.toml` | Verilator, RISC-V GCC, Vivado |
| `verification/check_system_netlist.py` | Ports, clock periods and storage primitives of the synthesized Urbana system | `source/platform/urbana/platform.toml` | Verilator, RISC-V GCC, Vivado |
| `verification/memory_architecture.py` | The memory primitives' benches with an FPGA architecture's own files | `source/memory_primitives/architectures/series7/architecture.toml` | Verilator |
| `verification/memory_architecture.py` | The same with Altera's `altdpram` simulation model | `source/memory_primitives/architectures/agilex3/architecture.toml` | Verilator, Questa installation |

## Benches you create

| Bench | Checks | Guide |
| --- | --- | --- |
| `source/soc/peripherals/pwm_lab/tb/pwm_lab_tb.sv` | Custom PWM registers and waveform | [Add a peripheral](integration.md#5-test-registers-waveform-and-interrupts) |
| `source/memory_fabrics/lab/tb/lab_fabric_tb.sv` | Custom fabric arbitration | [Add a memory fabric](memory.md#4-test-arbitration-and-completion) |
