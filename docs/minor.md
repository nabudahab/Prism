# Use Minor

You will run the Minor core on its supplied SoC, compare a program with Spike and change one of its pipeline settings.

## Before you start

- [Tools](getting-started.md#2-install-the-tools) and the [Spike headers and libraries](verification.md#set-up-spike)
- [The Minor SoC manifest, `configs/minor.toml`](../configs/minor.toml)
- [Minor's core manifest, `source/core_tiles/minor/core.toml`](../source/core_tiles/minor/core.toml)
- [Choose a core](cores.md#choose-a-core)
- [gem5's description of MinorCPU](https://www.gem5.org/documentation/general_docs/cpu_models/minor_cpu)

## What Minor is

Minor is an in-order core that issues and retires up to two instructions in a cycle.
Its stages and scheduling rules follow gem5's MinorCPU model. To compare timing, use the
[same pipeline settings](#pipeline-settings) and measure a loop after its instructions and data
are in both caches. Even on cache hits, [load dependencies and branch recovery](#differences-from-gem5-minorcpu)
can change the cycle in which an instruction retires.

| Stage | Work |
| --- | --- |
| Fetch1 | Requests 8-byte lines from the instruction cache |
| Fetch2 | Cuts lines into 16- and 32-bit instructions and predicts branches and jumps |
| Decode | Expands 16-bit instructions and forms the groups that Execute takes |
| Execute | Issues in order to the functional units, reads and writes registers, and retires in order |

Execute issues an instruction when its unit is free and a scoreboard says that its
source registers will be ready in time. The units are the integer units, the multipliers, one
divider, one memory unit and one unit for CSR and system instructions.
Loads and stores pass through a load/store queue. A store to installed RAM
retires when it enters the store buffer. A later load takes its data from that buffer when the youngest
store there that overlaps it holds all of its bytes. If that store holds only some of them, the load waits until no
store in the buffer overlaps it. A device access starts only when its instruction is the oldest one in Execute and the data
cache has completed every older store.

Minor runs RV32I or RV32E with `c`, Zicsr and Zifencei, in machine mode. `m` is optional.
Keep `c` in the `isa` string; `make lint` stops without it. Leave `a` out; `make check` rejects it.

## 1. Run the supplied SoC

`configs/minor.toml` has one Minor tile with an instruction cache and the `probed_data`
data cache, on the direct fabric. Run:

```sh
make check configs/minor.toml
make lint configs/minor.toml
make sim configs/minor.toml BENCH=system_tb
```

Expect `PASS check:` with the manifest's path, lint output with no `%Warning` or `%Error`
lines, and a `PASS` line for each case.

To run the benches of the core alone, run its component suite:

```sh
make sim source/core_tiles/minor/core.toml
```

Expect a `Summary:` line and a final `PASS sim` line with the path of `source/core_tiles/minor/core.toml`.

## 2. Compare a program with Spike

Run:

```sh
make sim configs/minor.toml PROGRAM=benchmarks/binary_search.c
```

Expect `PASS system_tb case=binary_search`. Prism compares every
[retirement record](interfaces.md#retirement-report) with Spike, then final RAM. Two records can share
a cycle. The comparison uses their order.

For a shared-memory check, [select Minor in `configs/duo.toml`](configuration.md#2-change-the-core)
and run the following command with Spike set up.

```sh
make sim configs/duo.toml CASE=multihart_memory
```

Expect both harts to publish retirement records. Each hart writes its partial sum to RAM
before signalling completion. Hart 0 waits for both results and adds them. The
[shared-memory check](verification.md#compare-several-harts-with-spike) covers both instruction
streams and final RAM.

## 3. Change a pipeline setting

The `[microarchitecture]` table of Minor's `core.toml` holds the default pipeline. `core_settings` in a
`[[tiles]]` block changes it for that tile. For example, give the data cache a shorter path into the functional
units by adding this line to the block in `configs/minor.toml`:

```toml
core_settings = { LOAD_USE_BYPASS = 0 }
```

Run lint first, because it stops on a value that the RTL rejects and on settings above the [lint limit](#issue-and-retirement):

```sh
make lint configs/minor.toml
make sim configs/minor.toml PROGRAM=benchmarks/binary_search.c
```

Expect lint output with no `%Warning` or `%Error` lines, then `PASS system_tb case=binary_search`.
A changed setting moves the cycles in which instructions retire; the comparison with Spike still passes.
Delete the line to return to the default.

## Pipeline settings

Each key has the meaning of the gem5 parameter named beside it. To model the same
core in gem5, give that parameter the same value. gem5 groups the functional-unit
parameters in `MinorFU` objects.

### Front end

| Key | Legal values | gem5 parameter |
| --- | --- | --- |
| `FETCH1_LINE_BYTES` | 8 | `fetch1LineSnapWidth` and `fetch1LineWidth` |
| `FETCH1_FETCH_LIMIT` | 1 to 32 | `fetch1FetchLimit` |
| `FETCH2_INPUT_BUFFER` | 1 to 32 | `fetch2InputBufferSize` |
| `DECODE_WIDTH` | 1 or 2 | `decodeInputWidth` |
| `DECODE_INPUT_BUFFER` | 1 to 32 | `decodeInputBufferSize` |
| `BRANCH_DELAY` | 1 to 32 | `executeBranchDelay` |
| `BP_COUNTERS` | A power of two from 32 to 65,536 | Half of `LocalBP`'s `localPredictorSize`, which counts bits |
| `BTB_ENTRIES` | A power of two from 8 to 65,536 | `SimpleBTB`'s `numEntries` |
| `RAS_ENTRIES` | A power of two from 2 to 256 | `ReturnAddrStack`'s `numEntries` |

Minor's predictor follows gem5's `LocalBP` with a direct-mapped `SimpleBTB`, 16-bit tags, a `ReturnAddrStack` and no
indirect predictor. Give gem5's MinorCPU the same predictor and set its `instShiftAmt` to 0, because Minor's tables are
indexed from PC bit 0.

### Issue and retirement

| Key | Legal values | gem5 parameter |
| --- | --- | --- |
| `EXECUTE_INPUT_WIDTH` | 1 or 2 | `executeInputWidth` |
| `EXECUTE_INPUT_BUFFER` | 1 to 127 | `executeInputBufferSize` |
| `ISSUE_LIMIT` | 1 or 2 | `executeIssueLimit` |
| `MEM_ISSUE_LIMIT` | 1 or 2 | `executeMemoryIssueLimit` |
| `COMMIT_LIMIT` | 1 or 2 | `executeCommitLimit` |
| `COMMIT_LANES` | `COMMIT_LIMIT` to the capacity of the in-flight queue | None: gem5 has no such limit |
| `MEM_COMMIT_LIMIT` | 1 | `executeMemoryCommitLimit` |

`COMMIT_LANES` is the number of issued instructions, counted from the oldest, that Execute can remove from its in-flight queue
in one cycle, retired and discarded ones together. The capacity of that queue is the sum of:

- `INT_UNITS` x `INT_OP_LAT`
- with `m` in the `isa` string, `MUL_UNITS` x `MUL_OP_LAT` and `DIV_OP_LAT`
- `MEM_OP_LAT`, `MISC_OP_LAT`, `LSQ_REQUESTS`, `LSQ_TRANSFERS` and `ISSUE_LIMIT`

The supplied settings give 25. A larger `COMMIT_LANES` lets Minor follow gem5
behind longer [wrong paths](#in-the-core), and adds logic to the paths of the commit stage.

Keep the number of functional units times the number of instruction tags at most 8,192: `make lint` stops on a larger product,
even when every key is inside its range. The units are `INT_UNITS` plus 2 for the memory and miscellaneous units, and with `m` in
the `isa` string also `MUL_UNITS` plus 1 for the divider. The tags are the smallest power of two that is at least the capacity plus 2.
The supplied settings give 6 x 32 = 192. Four integer units with `INT_OP_LAT = 127` and the other supplied settings give
8 x 1,024 = 8,192, which lint accepts; five give 9 x 1,024 = 9,216, which lint rejects.

### Functional units

A unit's `OP_LAT` is the number of cycles from issue to the earliest retirement. Its
`SRC_LAT` is the number of cycles after issue by which it needs its source registers.

| Key | Legal values | gem5 parameter |
| --- | --- | --- |
| `INT_UNITS` | 1 to 32 | Number of integer units in the pool |
| `INT_OP_LAT` | More than `INT_SRC_LAT`, 2 to 127 | `opLat` |
| `INT_SRC_LAT` | 0 to 126 | `srcRegsRelativeLats` |
| `MUL_UNITS` | 1 to 32; also 0 without `m` | Number of multipliers in the pool |
| `MUL_OP_LAT` | More than `MUL_SRC_LAT`, 2 to 127 | `opLat` |
| `MUL_SRC_LAT` | 0 to 126 | `srcRegsRelativeLats` |
| `DIV_OP_LAT` | Up to 127, with room for the divider's cycles | `opLat` |
| `DIV_ISSUE_LAT` | `DIV_OP_LAT` to 127 | `issueLat` |
| `DIV_SRC_LAT` | 0 or more, with room for the divider's cycles | `srcRegsRelativeLats` |
| `DIV_BITS` | 1 to 32 | None: quotient bits per divider cycle |
| `MEM_OP_LAT` | `MEM_SRC_LAT` or more, 1 to 127 | `opLat` |
| `MEM_SRC_LAT` | 0 to 127 | `srcRegsRelativeLats` |
| `MEM_EXTRA_ASSUMED_LAT` | 0 to 127 | `extraAssumedLat` |
| `MISC_OP_LAT` | 1 to 127 | `opLat` |

The unit counts and latencies also count toward the [lint limit](#issue-and-retirement) on the in-flight queue.

The divider takes one cycle to start and one for each `DIV_BITS` of the 32 quotient bits, rounded up.
That number must not exceed `DIV_OP_LAT` minus the larger of `DIV_SRC_LAT` and 1. With
`DIV_BITS = 5` the divider takes 8 cycles, so a `DIV_OP_LAT` of 9 is the smallest that fits.

### Memory queues

| Key | Legal values | gem5 parameter |
| --- | --- | --- |
| `LSQ_REQUESTS` | 1 to 32 | `executeLSQRequestsQueueSize` |
| `LSQ_TRANSFERS` | 1 to 32 | `executeLSQTransfersQueueSize` |
| `STORE_BUFFER` | 1 to 32 | `executeLSQStoreBufferSize` |
| `LSQ_FORWARD_LAT` | 0 or 1 | None: 0 is gem5's timing |
| `LOAD_USE_BYPASS` | 0 or 1 | None: 1 is gem5's timing |

The last two keys exchange gem5's timing for shorter paths in the hardware:

- `LOAD_USE_BYPASS` decides what happens when load data arrives while a dependent integer, multiply or divide
  instruction already waits in its unit. With 1, the unit starts in the cycle the data arrives, which puts the
  data cache's read on the path into the unit. With 0, the unit first stores the data and starts one cycle later.
- `LSQ_FORWARD_LAT` applies to a load whose bytes all come from the store buffer. With 0, the load can finish in
  the cycle it enters the load/store queue. With 1, it finishes one cycle later from a register.

## Memory errors

A failed fetch or load raises its precise access fault, and a wrong-path one has no effect.
A misaligned halfword or word store raises its precise exception before it writes anything. A store outside installed RAM,
such as one to a device register, retires when its access succeeds and raises a precise store access fault when its access fails.

Minor retires a store to installed RAM when it enters the store buffer, before the data cache sees the
write. With the supplied data cache, a store that fails after retirement is recorded in `MWBERR`, which pends
machine interrupt 16, as on Base. With the uncached transport, or a data cache without a store queue, Minor
also reports a failed write or store refill in installed RAM this way, where Base raises a precise store
access fault. See [memory errors](memory.md#memory-errors).

## Differences from gem5 MinorCPU

Use these rules when you compare a Minor run with a gem5 run of the same program.

### In the core

- **A divide that waits for a load.** gem5 computes a result when the instruction retires. Minor's divider starts
  when its operands arrive. A divide whose operand comes from a load that is later than the scoreboard assumed
  therefore retires no earlier than the divider's cycles after the data. A multiply follows the same rule with its own cycles.
  A larger `DIV_BITS` shortens the wait at the cost of a longer path in the divider.

  gem5 sends no load or store while the oldest instruction waits for its own load data. If the instruction behind the late divide is such a load, Minor also holds
  the accesses behind that load, so the delay does not change their order at the cache.
- **A chain of integer instructions behind a late load.** When a load is later than the scoreboard assumed, the instructions that use its data wait at the
  ends of their units. gem5 can then retire two dependent instructions, such as `add` and a `slli` of its result, in one cycle. Minor computes one
  link of the chain per cycle, and each integer unit computes one result per cycle, so the later instruction can retire one cycle later than in gem5.
  The difference disappears when the code behind the chain waits for something else, such as the next cache miss.
- **An instruction behind a forwarded load.** A load that finds all its bytes in the store buffer takes them from there. An instruction that uses the data
  normally retires in the same cycle as in gem5: with `LSQ_FORWARD_LAT = 0` the load/store queue sends the value ahead when an older instruction, such as a divide, still holds the store back.
  It does so only when the last store in front of the load supplies all the bytes. In `div`, `sw`, `sw`, `lw`, `addi`, where `lw` reads the word of the first `sw`,
  the second `sw` holds the load and `addi` retires one cycle later than in gem5. With a multiply in place of `addi` the loss is two cycles.
- **An instruction behind a long wrong path.** After a mispredicted branch or a trap, Execute discards the
  wrong-path instructions that issued. gem5 discards every one that is ready to leave in the same cycle. Minor can need more cycles, because at most
  `COMMIT_LANES` instructions leave in a cycle, the retiring ones included. Until it leaves, each one that has reached the end of its
  functional unit keeps that unit occupied; a load or store that has entered the load/store queue, and an instruction that uses no unit, occupy none.
  An instruction on the correct path can therefore issue, retire or enter its trap later than in gem5. The program as a whole becomes slower only if
  it waits for that instruction, as it does at a CSR access.

  With the supplied settings, the wrong path fills the six lanes when an instruction waits at the end of both integer units, the multiplier, the
  divider and the memory unit, and one memory answer is ready in the same cycle. If a CSR access on the correct path comes next, gem5 retires it in that
  cycle and Minor one cycle later; a larger `COMMIT_LANES` removes this delay. The rule is the same for every instruction that uses no functional unit: WFI, FENCE and FENCE.I can
  retire later, and ECALL, EBREAK and an illegal instruction can enter their trap later. Wrong-path instructions that use no unit, such as FENCE, and failed fetches fill lanes too.

  In the extra cycle, a younger load can enter the load/store queue. The CSR access makes Execute discard that load, but the instructions fetched
  after the CSR access retire only when the load's answer has arrived. If the load misses the data cache, they wait for the miss. gem5 has the same wait in a run where
  the load enters before the CSR access retires, so a delay of one cycle can change the length of a pass by much more than one cycle.
- **A device access.** Both start a device access only when its instruction is the oldest one in Execute and the queues and the memory system have room. gem5 can do so
  in the cycle the access enters the load/store queue, and of the older stores it waits only for a buffered one that overlaps the access. Minor starts it in
  the next cycle at the earliest, and only when the data cache has completed every older store and no other access is using the data port or waiting for it.
- **FENCE and FENCE.I.** Minor's FENCE stops new memory accesses, waits until the data cache has completed every older store, and cleans the
  data cache before it retires. FENCE.I also stops fetching, waits for the fetches under way and invalidates the instruction cache. In gem5, FENCE is a barrier
  that takes a slot of the store buffer, FENCE.I makes the instructions after it start again at fetch, and neither cleans or invalidates a cache.
- **A long run of branches that fall through.** Minor holds a history record for each of at most 32 predictions, where gem5 has no limit. When a branch or
  jump that is taken, or was predicted taken, retires, its own record and all older ones train their counters and become free. One that was predicted
  taken to a wrong address does neither. A branch that falls through as predicted therefore waits for a later branch or jump.
  A prediction has no record if 32 records are held, or if the record that it would take still has a return-stack entry to restore after a misprediction.
  It is chosen from the counters, the BTB and the return stack as in gem5, but its training is late or missing: if the branch is taken or was predicted taken, it
  trains its counter only after the older records are free, so the next lookup can still read the old value, and only one such training can wait at a time; otherwise it
  does not train. If it was a call or return on a wrong path, its change to the return stack stays. Later predictions can therefore differ from gem5's.
- **Several returns on a wrong path.** A predicted return takes its address from the return stack. When its stack entry is empty, the BTB supplies the
  address if it holds one for that return. After a misprediction, gem5 restores the entries of all wrong-path returns at once, and Minor restores one in each cycle. With three or more
  such returns, a return that soon follows on the correct path can still read an entry that a wrong-path call wrote, and then gets the wrong predicted address.
  A second misprediction before the last entry is restored can leave the two return stacks different.

A different prediction changes only the cycles in which instructions retire.

The remaining differences concern faults, interrupts, WFI and cache maintenance. Leave these and fences out of the part of a
program that you compare.

### In the memory system

gem5 and Prism have different caches, so a cache miss costs a different number of cycles on each side.
For a cycle comparison, choose a program whose loop and data fit in both caches and measure it after a
first pass has filled them. Minor fixes these settings, so give them to gem5 beside the ones in [Pipeline settings](#pipeline-settings):

| gem5 setting | Value | What it matches |
| --- | --- | --- |
| `threadPolicy` | `RoundRobin` | While the oldest instruction waits for its memory answer, nothing retires and no access enters the load/store queue |
| Instruction cache `tag_latency` and `data_latency` | 1 | Fetch2 can use a line in the cycle after Fetch1's lookup hits |
| Data cache `tag_latency` and `data_latency` | 2 | A load that hits can retire two cycles after it is sent, or three if it is the second access sent in that cycle |
| `enableIdling` | `False` | gem5 then evaluates the pipeline in every cycle; resuming an idle one can cost a cycle |
| `executeMaxAccessesInMemory` | 2 | Loads and stores sent and not yet answered |
| `executeLSQMaxStoreBufferStoresPerCycle` | 2 | Stores that the store buffer sends in one cycle |

The two latencies of a cache count from the cycle that sends the request, with the cache's `sequential_access` off. They apply to hits while no other access holds the cache;
`response_latency` applies to misses.

For a comparison that includes misses, select the [nonblocking data cache](memory.md#nonblocking-data-cache) in the tile manifest:
`data_cache = "../../caches/nonblocking_data/component.toml"`. Minor raises `defer_ready`, so each miss, store misses included, completes when its
line arrives while later accesses hit, as in gem5. Give gem5's data cache the cache's line size (`DLINE_BYTES`), sets, ways and `write_buffers` equal to
its `WRITE_BUFFERS`; both caches stop taking requests while a victim fills the last free write buffer. Of the rows below, only the last then remains.

Two small differences remain with that cache:

- **An access that the cache refuses.** While a line that takes the last free write buffer installs, gem5's load/store queue holds the refused access where it is
  and moves nothing else until the cache accepts it. Minor learns of the refusal one cycle later, so another load or store can enter the queue or retire
  in those cycles.
- **Several eviction notices.** Both caches send two waiting notices in one cycle. gem5 can also send them in the cycle in which it requests a line, and
  Minor starts with the next one, so a later miss can meet a shorter queue in gem5.

With the supplied `probed_data` cache these differences remain:

| Subject | Prism | Effect on a comparison |
| --- | --- | --- |
| Data line | `probed_data` has 16-byte lines | A longer gem5 line takes fewer first misses on sequential data |
| Misses | Each cache completes one miss before it serves another access | gem5's caches can serve hits while a miss waits |
| Buffered stores | The data port serves one access at a time, and a load goes before a buffered store | A slot of the store buffer can become free later than in gem5, which matters when the buffer is full |
| Store miss | The cache's [store queue](memory.md#store-queue) takes the store when the cache is serving no miss, snoop or maintenance and the queue has room; otherwise the store waits | gem5 counts the store as a memory access until its line arrives, so a following load can wait there |
| Code and data in one line | A store does not invalidate the instruction cache, so a cached line stays until FENCE.I or until another line replaces it | gem5's caches are coherent, so such a store removes the line and a later lookup of it misses; align data away from code |

With `FETCH1_FETCH_LIMIT` and `FETCH2_INPUT_BUFFER` both above 2, a difference between the caches can last after the miss that caused it. An instruction-cache miss can then leave
several line requests in flight, and they stay in flight while later lookups hit. In gem5 and in Minor alike, each request beyond the first
delays the first instruction of every branch target and trap handler by one cycle. Because the two miss at different times, or answer a code miss and a data miss in a different order, one can hold
more requests than the other. They then stay apart by a cycle or more at every taken branch, misprediction and trap, until a full Fetch2 buffer or another instruction miss changes the
number. With either key at 2 or less, one request remains, so the supplied settings do not have this effect.
