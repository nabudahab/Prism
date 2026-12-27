# Change your hardware

Change the ISA, core, caches, tile count, memory, peripherals, clocks and board pins of the supplied SoC and system.

## Before you start

- [Install the tools](getting-started.md#2-install-the-tools)
- [Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga)
- [Glossary](glossary.md)

## Use the supplied manifests

Every recipe edits two supplied files in place:

- `configs/duo.toml` is your [SoC manifest](glossary.md): two
  [harts](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts),
  one per Base [tile](glossary.md), on the `atomic_snoop` [fabric](glossary.md).
- `configs/system.toml` is your [system manifest](glossary.md): it runs duo on a Nexys Video.

Copy a file first if you want to keep the original. Each recipe starts from the
supplied files; `git restore configs/duo.toml configs/system.toml` returns to them.
A recipe that edits a shared component file, which other SoCs also read, ends by
restoring that file with `git restore`.

Run every command from the repository root. After you edit your SoC manifest or a
component it uses, run the SoC checks:

```sh
make check configs/duo.toml
make lint configs/duo.toml
make sim configs/duo.toml
```

Expect `PASS check:` with the manifest's path, lint output with no `%Warning` or
`%Error` lines, and `PASS sim` with the manifest's path at the end of the suite.
[What the suite runs](build-system.md#what-the-suite-runs) lists what each kind of manifest runs.

After you edit your system manifest, run the board build:

```sh
make check configs/system.toml
make bitstream configs/system.toml
make program configs/system.toml
```

Expect `PASS check:`, a `bitstream:` line and a `PROGRAMMED:` line, as in
[Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga).
[After a hardware change](#after-a-hardware-change) lists the other steps each
recipe needs, such as refreshing the SDK.

C program comparisons with Spike run on any on-chip-RAM SoC whose tiles all publish
retirement records, including `configs/duo.toml` and `configs/base.toml`;
assembly program comparisons run on `configs/base.toml`, which has one Base tile
on the direct fabric. The [one-tile rule](build-system.md#verbs) lists the
boundaries that need one tile. Without the [Spike headers and libraries](verification.md#set-up-spike),
each comparison prints `SKIP`.

## Choices that depend on each other

Some choices work only together:

- The `live_data` data cache needs one tile on the direct fabric, because it has
  no [coherent bus](interfaces.md#coherent-bus) port.
- On `atomic_snoop`, each data cache is `probed_data`, `nonblocking_data` or the
  [uncached transport](glossary.md). Slots may use different cores; with A, each
  slot's core must declare `shared_memory_atomics`, as Base, Singlecycle and
  Hazard3 do.
- Singlecycle rejects `m`. Minor rejects `a` and needs `c`.
- Software for a tile array uses the ISA every slot implements, and the A
  extension only when every slot has it.
- A bus-master peripheral, such as [DMA](dma.md), needs a fabric with master
  ports; both supplied fabrics have them. On the direct fabric it also needs a
  data cache with a coherent bus port, so a SoC using `live_data` cannot install one.
- RAM origin and size are multiples of the data cache's line size, and ROM and
  RAM origins and sizes are multiples of the instruction cache's line size.
- A UART bridge needs every target SoC on one 100-MHz peripheral clock, each with a
  [boot service](glossary.md).
- The supplied interrupt controller serves up to 32 harts.
- Spike comparison checks every retirement record, on one hart or several. The
  Prism Hazard3 tile publishes no retirement records; on several harts where any
  tile lacks them, it compares final RAM only.
- Each Pmod pin has one driver, and an eight-bit GPIO bank on one Pmod uses all
  eight of its pins ([pin rules](fpga.md#4-connect-signals-to-board-pins)).

## 1. Choose ISA extensions

Each `[[tiles]]` block of your SoC manifest sets its core's ISA in one
[ISA string](https://docs.riscv.org/reference/isa/v20260120/unpriv/naming.html#naming).
The block in `configs/duo.toml` contains:

```toml
isa = "rv32imac_zicsr_zifencei"
```

A block without an `isa` line uses the default in the core's `core.toml`.

| Letter | Adds | Cores |
| --- | --- | --- |
| `m` | Multiply and divide | Base, Minor |
| `a` | LR.W, SC.W and the AMOs | Base, Singlecycle |
| `c` | 16-bit compressed encodings | Base, Singlecycle, Minor |
| `e` in place of `i` | Sixteen integer registers instead of 32 | Base, Singlecycle, Minor |

Keep the letters in this order and keep `_zicsr_zifencei`, which adds
[CSR instructions](https://docs.riscv.org/reference/isa/v20260120/unpriv/zicsr.html#csrinsts)
and [FENCE.I](https://docs.riscv.org/reference/isa/v20260120/unpriv/zifencei.html#zifencei).
The SDK, the application build and Spike use the requested ISA. `make check`
rejects a letter outside the native ISA that the core's package declares, and
checks that its MISA bits agree with that ISA; it does not execute instructions.
The SoC suite and the [Spike comparison](verification.md#6-compare-programs-with-spike)
test what the core executes. For Hazard3, see [Configure Hazard3](#configure-hazard3).

The line applies to this SoC only. `configs/base.toml` has its own, which the
one-tile commands below use. Rebuild firmware after an ISA
change, following [After a hardware change](#after-a-hardware-change).

### Multiply and divide

In `configs/duo.toml`, delete `m` to build Base without its multiplier and divider:

```toml
isa = "rv32iac_zicsr_zifencei"
```

Run the SoC checks. Expect them to pass. Without `m`, MUL, MULH, MULHSU, MULHU,
DIV, DIVU, REM and REMU raise illegal-instruction traps, and the SDK compiles for
`rv32iac_zicsr_zifencei`. [Multiply and divide](cores.md#multiply-and-divide)
gives Base's latencies. Set `isa` back to `rv32imac_zicsr_zifencei`.

### Atomic instructions

Base and Singlecycle execute
[LR.W and SC.W](https://docs.riscv.org/reference/isa/v20260120/unpriv/a-st-ext.html#sec:lrsc)
and the [AMOs](https://docs.riscv.org/reference/isa/v20260120/unpriv/a-st-ext.html#sec:amo)
(swap, add, XOR, AND, OR, signed and unsigned minimum and maximum) when their
string includes `a`, and [`misa`](https://docs.riscv.org/reference/isa/v20260120/priv/machine.html#misa)
reports A. Base keeps them atomic against the other tiles on `atomic_snoop`, so
both harts of your SoC can use them.
[How Base executes atomics](cores.md#how-base-executes-atomics) and
[How Singlecycle executes atomics](cores.md#how-singlecycle-executes-atomics)
describe the reservation, DMA and trap rules.

The core's `RESERVATION_BYTES` setting is 4 by default. To change it, add this line
to the `[[tiles]]` block of `configs/duo.toml` and of `configs/base.toml`:

```toml
core_settings = { RESERVATION_BYTES = 64 }
```

LR.W reserves the naturally aligned block of `RESERVATION_BYTES` bytes that holds
its word, so a later SC.W to any word of that block can succeed. Use a power of two
of at least 4. Prism's Spike comparison gives Spike the same size, up to 512 bytes;
sizes above 4 need a Spike build that accepts the `za8rs` to `za512rs` extensions.
Run:

```sh
make check configs/duo.toml
make sim configs/duo.toml CASE=coherent_atomics
make sim configs/base.toml PROGRAM=verification/programs/rv32a.S
```

Expect `PASS check:`, then `PASS system_tb case=coherent_atomics` when both harts
finish contending for the same atomic counters, then `PASS core_tile_tb case=rv32a`
when the retirement records and final RAM match Spike. Delete the two
`core_settings` lines.

To build Base without atomic hardware, delete `a` from the `isa` line of
`configs/duo.toml`:

```toml
isa = "rv32imc_zicsr_zifencei"
```

Run `make check` and `make lint` on your SoC manifest and expect both to pass.
Without `a`, the atomic encodings raise illegal-instruction traps. Set `isa` back to
`rv32imac_zicsr_zifencei`.

### Compressed instructions

Base and Singlecycle accept the 16-bit C encodings when their string includes `c`.
Instructions then start on any 2-byte boundary, so jumps, branches and
[MRET](https://docs.riscv.org/reference/isa/v20260120/priv/machine.html#otherpriv) can
target any even address, and `misa` reports C.
[Compressed instructions](cores.md#compressed-instructions) describes how Base
fetches them. With the supplied string, compare the 16-bit encodings with Spike:

```sh
make sim configs/base.toml PROGRAM=verification/programs/rv32c.S
```

Expect `PASS core_tile_tb case=rv32c` when the retirement records and final RAM
match Spike. To build Base without 16-bit fetch and decode logic, delete `c` in
`configs/duo.toml`:

```toml
isa = "rv32ima_zicsr_zifencei"
```

Run the SoC checks. Expect them to pass; 16-bit encodings then raise
illegal-instruction traps, and the SDK compiles 32-bit instructions only.
Set `isa` back to `rv32imac_zicsr_zifencei`.

### Choose I or E

Use `e` in place of `i` to build sixteen integer registers, x0–x15. Set the line in
`configs/duo.toml` and `configs/base.toml`:

```toml
isa = "rv32emac_zicsr_zifencei"
```

Instructions using x16–x31 as a source or destination raise an illegal-instruction
trap. Immediate values, CSR immediate operands and ignored FENCE fields keep
their full encoded widths, and `misa` reports E instead of I. The compiler
[ABI](https://gcc.gnu.org/onlinedocs/gcc/RISC-V-Options.html#index-mabi-6) is
`ilp32e` for E and `ilp32` for I; the boot service and application runtime build for either.
Run the [SoC checks](#use-the-supplied-manifests). Expect the duo suite, including the
register-file bench's I and E trials, to end with `PASS sim`.
Compare the E program on one Base tile with Spike:

```sh
make sim configs/base.toml PROGRAM=verification/programs/rv32e.S
```

Expect `PASS core_tile_tb case=rv32e` when the program handles its upper-register
traps and its retirement records and final RAM match Spike.
Set `isa` back to `rv32imac_zicsr_zifencei` in both files.

### Set divider iterations and AMO latency

`core_settings` in a `[[tiles]]` block changes the core's settings for that tile.
The `[microarchitecture]` table of the core's `core.toml` holds the defaults and names
every setting. For example, add this line to the block in `configs/duo.toml`:

```toml
core_settings = { DIV_BITS = 1, AMO_ALU_CYCLES = 0 }
```

`DIV_BITS`, from 1 to 32, sets the quotient bits Base's divider computes per
iteration. Minor has [its own `DIV_BITS`](minor.md#functional-units), and `make check`
rejects the setting on the other supplied cores.
`AMO_ALU_CYCLES`, 0 or 1, applies to Base with `a`. With `1`, a register holds the
AMO ALU's result, so an AMO's write starts one cycle later and the ALU stays off
the D-cache write path; with `0`, the ALU result reaches the cache directly.
AMOSWAP writes rs2 without the ALU in both cases. `RESERVATION_BYTES` sets the
LR/SC reservation size described in [Atomic instructions](#atomic-instructions).
Cache settings belong to their cache; see [Change caches](#change-caches).

Run the SoC checks. Expect them to pass; the divider bench
checks the results and latency for the new `DIV_BITS`. To run that bench alone, use:

```sh
make sim configs/duo.toml BENCH=divider_tb
```

Expect `PASS divider_tb: core contract`. `make sim source/core_tiles/base/core.toml`
tests the core's defaults, so test your settings through your SoC manifest.
Delete the `core_settings` line to return to the defaults.

### Enable Base event counters

In `configs/duo.toml`, set `core_settings = { EVENT_COUNTERS = true }` in the
`[[tiles]]` block. Rebuild the FPGA image to use the
[read-only counters](cores.md#hardware-event-counters) on a board.
The default is `false`. The simulation option `PROFILE=1` works independently.

```sh
make check configs/duo.toml
make sim configs/duo.toml BENCH=csr_file_tb
make sim configs/duo.toml BENCH=datapath_tb CASE=directed
```

Expect the CSR checks to pass and the directed program to read one control
transfer and one redirect.
Delete the `core_settings` line to return to the default.

### Choose Base branch prediction

Add this line to the `[[tiles]]` block of `configs/base.toml`. This example selects
static backward taken, forward not taken prediction with 16 PC-tagged targets.

```toml
core_settings = { PREDICTOR = "btfnt", BTB = "pc_tagged", BTB_INDEX_W = 4 }
```

Set `PREDICTOR = "none"` to fetch sequentially even for JAL.
Set `PREDICTOR = "always_taken"` to take every conditional branch and JAL,
or `PREDICTOR = "bimodal"` to use the counter table. JALR resolves in EX.
With `BTB = "off"`, the selected direction policy still applies and fetch
computes the target from the instruction. Set `BTB = "untagged"` to share
targets at the same index. See [branch prediction](cores.md#branch-prediction)
for the cold and trained behavior.

| Setting | Values | Meaning |
| --- | --- | --- |
| `BHT_INDEX_W` | 1–10 | Index bits for 2–1024 direction counters |
| `BHT_COUNTER_BITS` | 1–4 | Bits per saturating counter |
| `BTB_INDEX_W` | 1–8 | Index bits for 2–256 targets |

```sh
make check configs/base.toml
make sim configs/base.toml BENCH=branch_pred_tb
make benchmark configs/base.toml PROGRAM=benchmarks/binary_search.c PROFILE=1
```

Expect the predictor checks to pass and the benchmark to print a profile
path. Save the profile before changing the settings to
[compare profiles](verification.md#profile-stalls-and-compare-runs).
Delete the `core_settings` line to return to the defaults.

### Configure Hazard3

In [step 2 of the Hazard3 guide](hazard3.md#2-test-the-connection), select the
Hazard3 core in `configs/base.toml`. Edit
`source/core_tiles/hazard3/core.toml` to change the CPU and firmware ISA.
For example, use:

```toml
isa = "rv32imac_zicsr_zifencei"
```

Under `[microarchitecture]`, set these values to select machine mode and
omit the optional Hazard3 extensions:

```toml
U_MODE = false
XH3BEXTM = false
XH3IRQ = false
XH3PMPM = false
XH3POWER = false
```

Under `[capabilities]`, match `privilege_modes` to the requested CPU mode:

```toml
privilege_modes = ["m"]
```

Run:

```sh
make check configs/base.toml
make lint configs/base.toml
make sim source/core_tiles/hazard3/core.toml
```

Expect the checks and component benches to pass. The firmware profile is
RV32IMAC with Zicsr and Zifencei; MISA reports M, A, C, I and X (Xh3misa
is always present). With XH3IRQ disabled, enable external interrupts through
the machine interrupt CSRs without programming the Hazard3 interrupt controller.

The ISA can select `e` instead of `i`, `m`, `a`, `c`, `b`, and the named
extensions Zba, Zbb, Zbs, Zbc, Zbkb, Zbkx, Zcb, Zcmp, Zilsd, Zclsd and Zifencei.
B selects Zba, Zbb and Zbs as a group. Zbkb requires Zbb, Zcb and Zcmp require
C, and Zclsd requires both Zilsd and C. Without Zifencei, the CPU is built without
its branch predictor. Keep Zicsr for the machine CSRs.
For firmware built with the [required GCC](getting-started.md#2-install-the-tools),
leave Zilsd and Zclsd disabled. To enable U mode, set `U_MODE = true` and
`privilege_modes = ["m", "u"]` together. See the
[Hazard3 native CPU reference](hazard3.md#native-cpu-reference) for the pinned
CPU's extension behavior.

Restore the manifests:

```sh
git restore source/core_tiles/hazard3/core.toml configs/base.toml
```

## 2. Change the core

A `[[tiles]]` block in your SoC manifest describes a [tile](glossary.md): one core and
its caches. `count` repeats it. These are the supplied cores and the caches that their
benches run with:

| `core` | Core | Caches |
| --- | --- | --- |
| `../source/core_tiles/base/core.toml` | Base | Instruction cache and `probed_data` |
| `../source/core_tiles/singlecycle/core.toml` | Singlecycle | Uncached transport on both channels |
| `../source/core_tiles/minor/core.toml` | Minor | Instruction cache and `probed_data` |
| `../source/core_tiles/hazard3/core.toml` | Hazard3 | Uncached transport on both channels |
| `../source/core_tiles/serv/core.toml` | SERV | Uncached transport on both channels |

To use Singlecycle, replace the `[[tiles]]` block in `configs/duo.toml` with:

```toml
[[tiles]]
count = 2
core = "../source/core_tiles/singlecycle/core.toml"
instruction_cache = "../source/caches/uncached/component.toml"
data_cache = "../source/caches/uncached/component.toml"
```

The block has no `isa` line because each core has its own default ISA and accepts
different letters.

Run the SoC checks. Expect them to pass with two Singlecycle harts and the same
memories and peripherals. Singlecycle's supplied ISA is `rv32i_zicsr_zifencei`;
[Choose ISA extensions](#1-choose-isa-extensions) lists the letters it accepts.

To run two Minor harts, replace the block with this one and keep the `atomic_snoop`
fabric.

```toml
[[tiles]]
count = 2
core = "../source/core_tiles/minor/core.toml"
instruction_cache = "../source/caches/instruction/component.toml"
data_cache = "../source/caches/probed_data/component.toml"
```

Run `make check configs/duo.toml` and `make lint configs/duo.toml`. Expect both to pass.
The fabric keeps the data caches coherent. Minor lacks the A extension, so use software
that can synchronize without atomic instructions. [Use Minor](minor.md) covers the
one-tile `configs/minor.toml` and a shared-memory check for two harts.

To use Hazard3, [install its source](hazard3.md#1-install-the-pinned-source),
then set the direct fabric:

```toml
fabric = "../source/memory_fabrics/direct/fabric.toml"
```

and replace the block with one Hazard3 tile:

```toml
[[tiles]]
core = "../source/core_tiles/hazard3/core.toml"
instruction_cache = "../source/caches/uncached/component.toml"
data_cache = "../source/caches/uncached/component.toml"
```

Run `make check` and `make lint` on your SoC manifest and expect both to pass.
The [Hazard3 guide](hazard3.md#2-test-the-connection) tests the adapters and
simulates an application on `configs/base.toml`. It uses the edits above to
[build for the board](hazard3.md#4-build-for-the-board).

To use SERV, [install its source](serv.md#1-install-the-pinned-source), then use
the Singlecycle block with SERV's `core` path. The
[SERV guide](serv.md) tests it and chooses its datapath width.

### Change caches

A `[[tiles]]` block names one component for each channel. The block in
`configs/duo.toml` contains:

```toml
instruction_cache = "../source/caches/instruction/component.toml"
data_cache = "../source/caches/probed_data/component.toml"
```

Each tile gets its own copy of the caches. To remove a cache, select the
[uncached transport](glossary.md) for that channel:

```toml
instruction_cache = "../source/caches/uncached/component.toml"
data_cache = "../source/caches/uncached/component.toml"
```

Run the SoC checks. Expect them to pass. Instruction and data choices are
independent, and `probed_data` and the uncached transport work with each supplied
core.

To let a load or store hit during a [posted store refill](memory.md#nonblocking-data-cache),
change `data_cache` in the block:

```toml
data_cache = "../source/caches/nonblocking_data/component.toml"
```

```sh
make check configs/duo.toml
make lint configs/duo.toml
make sim source/caches/nonblocking_data/component.toml
```

Expect both checks to pass, then `PASS` lines for `nonblocking_cache_tb`,
`nonblocking_data_tb` and the cases of Base's `core_tile_tb`. Cases that compare
programs with Spike print `SKIP` until you [set up Spike](verification.md#set-up-spike).
The suite also prints `SKIP nonblocking_cache_tb hit pair order`, because that check
needs `REPLACEMENT_POLICY = "LRU"`.

The `live_data` cache has no coherent bus port, so it needs
one tile on the direct fabric, which `configs/base.toml` has. Set this line in its block:

```toml
data_cache = "../source/caches/live_data/component.toml"
```

Run `make check` and `make lint` on `configs/base.toml` and expect them to pass. On
`atomic_snoop`, `make check` rejects `live_data` with `requires interfaces.coherent`.

The `[microarchitecture]` table of the cache's own `component.toml` holds the default
geometry. To change it for one tile, write the cache as a component with `settings`.
Capacity is sets × ways × line bytes:

| Setting | Meaning | Accepted values, supplied value |
| --- | --- | --- |
| `IIDX_W` | Base-two logarithm of the instruction cache's set count | 1–28, 4 |
| `IWAYS` | Instruction cache lines per set | 1, 2, 4, 8; 1 |
| `ILINE_BYTES` | Instruction cache line size in bytes | 8, 16, 32, 64; 8 |
| `DIDX_W` | Base-two logarithm of the data cache's set count | 1–27, 3 |
| `DWAYS` | Data cache lines per set | 1, 2, 4, 8; 2 |
| `DLINE_BYTES` | Data cache line size in bytes | 8, 16, 32, 64; 16 |
| `STORE_QUEUE_SIZE` | `probed_data` [store queue](memory.md#store-queue) entries; `0` removes the queue | 0–2147483647, 4 |

The `I` settings belong to `instruction_cache` and the `D` settings to `data_cache`.
A miss uses the lowest invalid way first.
[Choose a replacement policy](#choose-a-replacement-policy) for full sets. A line moves as `LINE_BYTES / 8` fabric [beats](glossary.md).

`make check` also rejects these combinations:

- an index width and line size that leave no tag bit of a 32-bit address;
- a RAM origin or size that is not a whole number of data-cache lines, or a ROM
  or RAM origin or size that is not a whole number of instruction-cache lines;
- a coherent line size outside the fabric's supported sizes or a mix of line
  sizes among allocating data caches on one fabric.

On `atomic_snoop` and `direct`, the allocating data caches supply the shared
line size. A SoC with only nonallocating participants uses 16 bytes. Tiles
on one fabric can use different data-cache set counts and ways, and choose
their instruction-cache geometry independently.

Each range lists every value the cache manifest accepts: what a 32-bit address,
with at least one tag bit at the supplied line size, or the signed RTL parameter
can represent. Practical sizes are far smaller: cache storage doubles with each
index bit, and each store-queue entry adds its own registers and address
comparison, so choose values that your FPGA and simulation host can hold.
`probed_data` stores its lines in [`lut_ram`](memory.md#use-a-memory-in-your-rtl) while
sets × `DLINE_BYTES` / 8 is at most 64, as in the supplied cache, and in `block_ram` above that.
[`make synth`](build-system.md#verbs) reports the utilization of a build.

The supplied benches derive their addresses from the selected geometry.

- `icache_tb` visits every line of a direct-mapped cache with eight-byte lines and
  your set count, up to 4096 lines. For larger caches, it visits the first and last
  indices and each index with one bit set or one bit clear. Its geometry trials
  run several fixed combinations of sets, ways and line size, and one with your
  settings.
- The `live_data` `dcache_tb` runs the same kind of geometry trials. A trial whose
  test lines do not fit in installed RAM prints a `SKIP` line.
- The `probed_data` `dcache_tb` exercises the selected geometry with direct
  and queued stores, peer refills, a masked master read and a tile clock
  crossing. Its eviction trial requires the same-set addresses to fit within
  installed RAM. The two-way, 16-byte geometry also runs directed timing and
  error fixtures with `LRU` and `TREE_PLRU`.
- A data cache clean or halt visits every set, at least one clock cycle per set.
  Base `core_tile_tb` directed cases and the tile and SoC program runners add
  the extra scan cycles above the eight-set baseline to their default cycle
  limits. An explicit `MAX_CYCLES` override uses the value you pass.

To use eight-way data caches with 64-byte lines in both tiles of duo, change
`data_cache` in the block to:

```toml
data_cache = { component = "../source/caches/probed_data/component.toml", settings = { DWAYS = 8, DLINE_BYTES = 64 } }
```

```sh
make check configs/duo.toml
make lint configs/duo.toml
make sim configs/duo.toml BENCH=dcache_tb
```

Expect `PASS check:`, lint without warnings and `PASS: dcache geometry` for both
store-queue trials. `make sim source/caches/probed_data/component.toml` tests the
cache's defaults, so test your settings through your SoC manifest.

Follow [the rebuild table](#after-a-hardware-change) after changing a cache.

### Choose a replacement policy

Set `REPLACEMENT_POLICY` in the `settings` of each cache.
The instruction and data caches can use different policies, and so can the tiles.

| Value | Victim in a full set | What changes the order |
| --- | --- | --- |
| `TREE_PLRU` (default) | Follow the least recently used child at each level | Hits and insertions |
| `LRU` | Least recently used line | Hits and insertions |
| `FIFO` | Earliest installed resident line | Insertions |
| `RANDOM` | Way from the cache's pseudorandom sequence | Each successful insertion advances the sequence |

A one-way set always uses way zero. For `RANDOM`, set `RANDOM_SEED` to an
integer from 1 through 65535 to reproduce a sequence from reset.

For an eight-way instruction cache with two groups of four ways, change
`instruction_cache` in the block of `configs/duo.toml` to the following. The other
settings keep the cache's defaults.

```toml
instruction_cache = { component = "../source/caches/instruction/component.toml", settings = { IWAYS = 8, REPLACEMENT_POLICY = "TREE_PLRU", PLRU_LEVELS = [2, 8] } }
```

Each entry counts all children at one level, starting below the root.
Divide each count by the previous count to get the fanout, starting with one
root. Use strictly increasing powers of two from 2 through the way count.
The last entry must equal the way count. Omit `PLRU_LEVELS` for a binary
tree or when using another policy.

```sh
make check configs/duo.toml
make lint configs/duo.toml
make sim configs/duo.toml BENCH=icache_tb
```

Expect `PASS check:`, lint without warnings and a passing instruction cache bench.
The [replacement logic](memory.md#replacement-order) also serves both data caches.

## 3. Change the tile count or fabric

Your SoC manifest repeats one tile on the `atomic_snoop` fabric, which
keeps the tiles' data caches coherent:

```toml
fabric = "../source/memory_fabrics/atomic_snoop/fabric.toml"

[[tiles]]
count = 2
```

Each tile sits in a numbered [slot](glossary.md); slot n runs hart n, whose
[`mhartid`](https://docs.riscv.org/reference/isa/v20260120/priv/machine.html#2-1-1-5-hart-id-mhartid-register)
reads n. To change the hart count, set `count`, for example to `4`, then run:

```sh
make check configs/duo.toml
make lint configs/duo.toml
make sim configs/duo.toml CASE=directed_array
```

Expect `PASS check:`, lint output with no `%Warning` or `%Error` lines, then
`PASS system_tb case=directed_array` once every tile fetches and retires.

Every hart starts in the boot service with a private stack. Hart 0 loads
applications and enters `main`; the others park until
[software interrupt workers](firmware.md#multi-hart-applications) run. The
application runtime reserves 2 KiB of stack per hart. At 32 harts, the limit of
the supplied interrupt controller, those stacks use all 64 KiB of the supplied RAM,
so [increase RAM](#4-change-ram-or-rom-size) to leave room for the application.

To give the slots different tiles, write one `[[tiles]]` block for each. Blocks fill the
slots in order, and each can choose its own core, ISA, settings and caches. In
`configs/duo.toml`, replace the block with:

```toml
[[tiles]] # Hart 0: Base with an eight-way data cache.
core = "../source/core_tiles/base/core.toml"
instruction_cache = "../source/caches/instruction/component.toml"
data_cache = { component = "../source/caches/probed_data/component.toml", settings = { DWAYS = 8 } }

[[tiles]] # Hart 1: Base without multiply, branch prediction or caches.
core = "../source/core_tiles/base/core.toml"
isa = "rv32iac_zicsr_zifencei"
core_settings = { PREDICTOR = "none" }
instruction_cache = "../source/caches/uncached/component.toml"
data_cache = "../source/caches/uncached/component.toml"
```

Run the three commands above and expect the same results. `BENCH=<core bench>` runs that
bench once for each Base tile, with the tile's settings. A slot whose data
transport lacks the fabric's coherent interface fails `make check` with its slot
number and component path. Uncached slots can read data that a cached slot holds
dirty, because the [coherent bus](interfaces.md#coherent-bus) supplies it;
[clean-line policy](memory.md#choose-the-clean-line-source) chooses whether memory
or a peer cache supplies clean lines.

Slots can also use different cores. Singlecycle needs A to share atomics with
the other harts, and C to run their compressed code, so its block sets `isa`.
Hazard3 needs its [pinned source](hazard3.md#1-install-the-pinned-source).
In `configs/duo.toml`, set the blocks to:

```toml
[[tiles]] # Hart 0
core = "../source/core_tiles/base/core.toml"
instruction_cache = "../source/caches/instruction/component.toml"
data_cache = "../source/caches/probed_data/component.toml"

[[tiles]] # Hart 1
core = "../source/core_tiles/singlecycle/core.toml"
isa = "rv32iac_zicsr_zifencei"
instruction_cache = "../source/caches/uncached/component.toml"
data_cache = "../source/caches/uncached/component.toml"

[[tiles]] # Hart 2
core = "../source/core_tiles/hazard3/core.toml"
instruction_cache = "../source/caches/uncached/component.toml"
data_cache = "../source/caches/uncached/component.toml"
```

Run:

```sh
make check configs/duo.toml
make sim configs/duo.toml CASE=coherent_atomics
```

Expect `PASS check:` and `PASS system_tb case=coherent_atomics`.
The `Generated inputs:` directory's `software-target.json` gives the profile every
hart implements, `rv32iac_zicsr_zifencei` here, and `prism_harts.h` gives each
hart's own profile for [code that runs on one hart](firmware.md#code-for-one-harts-isa).
Each slot compiles its own copy of its core's Prism sources; slots with the same
[`[vendor]` sources](manifests.md#core-components) share one copy of them.

The direct fabric serves one tile of any supplied core and gives data priority
over fetches. `configs/base.toml` uses it, with one `[[tiles]]` block and no `count`:

```toml
fabric = "../source/memory_fabrics/direct/fabric.toml"
```

A SoC on `atomic_snoop` is a [tile array](glossary.md) even with one tile.
To write another fabric, follow [Add a memory fabric](memory.md#add-a-memory-fabric),
set your SoC manifest's `fabric` line to that component's manifest, and run
`make check` and `make lint`. Expect interface checks to accept a compatible
fabric and to reject incompatible ports or tile counts.
See the [roadmap](roadmap.md#data-cache-coherence) for planned multi-hart work.

## 4. Change RAM or ROM size

The [memory map](glossary.md), `source/soc/memory.toml`, sets the storage sizes.
Change one size, for example:

```toml
ram_bytes = 131072
```

Run `make check` and `make lint` on your SoC manifest. Expect both to pass, and
expect `prism_memory_map.h`, in the directory that the `Generated inputs:` line
names, to define `PRISM_RAM_BYTES` as `0x00020000` (128 KiB).

Change `rom_bytes` to resize ROM. Sizes are positive multiples of eight and fit
their reserved windows. RAM origin and size are also multiples of the data
cache's line size, 16 bytes as supplied, and ROM and RAM origins and sizes are
multiples of the instruction cache's line size, 8 bytes as supplied, so every
cache line refills from installed storage. The boot service image
must fit in ROM. [Memory map rules](memory.md#memory-map-rules) list the other rules.
Follow [the rebuild table](#after-a-hardware-change). Every supplied SoC and test
SoC reads this map, so restore it:

```sh
git restore source/soc/memory.toml
```

## 5. Add or remove a peripheral

Each `[peripherals.<name>]` block in your SoC manifest installs one device. The
key, such as `gpio_a` or `uart`, is the device name. Use lowercase letters, digits
and underscores. In each block, `component` names the implementation and
`connections` maps the device's ports to SoC port names. The device name supplies
the other choices:

| Choice | Default |
| --- | --- |
| `region`, the [region](glossary.md) holding its registers | The memory-map region with the device name |
| `interrupt`, for a device with an external interrupt output | The memory-map interrupt source with the device name |
| `interrupt`, for the timer | The CPU timer input |
| C names in the SDK | `PRISM_<NAME>` for the registers, `PRISM_<NAME>_BASE`, and `PRISM_IRQ_<NAME>_BIT`, `_MASK` and `_CLAIM_ID` for a routed interrupt |

`<NAME>` is the device name in uppercase. Set `interrupt = false` to leave a
device's interrupt output unconnected. Set `region` or `interrupt` in the block only
when the device uses a region or source with another name, such as two devices
that share one region at different `offset` values.
[Interrupt controller](peripherals.md#interrupt-controller) explains the three
interrupt macros.

### Add a device

The supplied map, `source/soc/memory.toml`, reserves a region and an interrupt
source for each supplied device under its usual name, such as `gpio_b`, `i2c`,
`watchdog` or `dma`. For those devices, skip step 1. This example adds a third
GPIO bank, `gpio_c`, which the supplied map does not reserve.

1. In `source/soc/memory.toml`, add a source under `[interrupts]`:

   ```toml
   gpio_c = 10
   ```

   and a region under `[mmio.regions]`:

   ```toml
   gpio_c = { base = 0x40012000, bytes = 0x1000, registers = "peripherals/gpio/component.toml" }
   ```

   Source 10 and address `0x40012000` are unused in the supplied map.
   [Memory map rules](memory.md#memory-map-rules) list what a region must satisfy.

2. Append to `configs/duo.toml`:

   ```toml
   [peripherals.gpio_c] # GPIO C: eight inputs, outputs and output enables.
   component = "../source/soc/peripherals/gpio/component.toml"
   connections = { gpio_in = "gpio_c_in", gpio_out = "gpio_c_out", gpio_oe = "gpio_c_oe" }
   ```

   Each device guide gives the `component` and `connections` lines for its device.

3. Run the SoC checks. Expect them to pass. An SDK that `make sdk` exports from
   your SoC manifest then defines `PRISM_GPIO_C` and `PRISM_IRQ_GPIO_C_BIT`.

4. If your SoC also installs a [watchdog](watchdog.md), each device it can preserve
   needs an entry in the map's `[exempt]` table. The supplied map has one for each
   supplied device that the watchdog can preserve. For another device, `make check` stops and prints the line to
   add, with the lowest unused bit:

   ```text
   make: Slot 0: gpio_c: installed eligible block in region 'gpio_c' at offset 0x0 needs a map exempt assignment. Add this line under [exempt]
   gpio_c = { bit = 6, region = "gpio_c" }
   ```

   Paste the second line under `[exempt]` in the map, then run `make check` again
   and expect it to pass.

5. A SoC port that no line under `[board.pins]` names stays unconnected, so
   `make check configs/system.toml` still passes. To use the ports on the board,
   route them as in [Change board pins](#7-change-board-pins), then run the board build.

6. Every supplied SoC and test SoC reads the map, so delete the
   `[peripherals.gpio_c]` block from your SoC manifest and restore the map:

   ```sh
   git restore source/soc/memory.toml
   ```

### Remove a device

Delete the device's block from your SoC manifest and every line under
`[board.pins]` in your system manifest that names its ports. For PWM, delete the
`[peripherals.pwm]` block and the `jb` line. Then run:

```sh
make check configs/duo.toml
make lint configs/duo.toml
make check configs/system.toml
```

Expect each command to pass. A pin line left for a removed device fails the
system check, here with `mcu_pwm_out: I/O width requires routed SoC ports of one width`. Keep UART for the boot
service and the interrupt controller for external interrupts. The
[DMA guide](dma.md) also binds UART request outputs through `dma_requests`; the
memory map numbers the request lines, and your SoC manifest routes them.

## 6. Change the CPU clock

In your system manifest's `[clocks]` table, change:

```toml
cpu = 20
```

Run the board build. Expect `PASS check:`. A lower CPU clock relaxes only paths
within the CPU clock domain, so the build can still miss timing on another path,
such as an SPI pad return; if it stops, [read the worst path](fpga.md#read-the-worst-path).
A build that meets timing ends with a `PROGRAMMED:` line. The Nexys Video accepts `1000 / N` MHz for integer `N`
from 8 through 128, such as 20, 25, 40, 50 and 62.5. For another rate, `make check`
stops before synthesis and suggests the nearest accepted rates:

```text
make: cpu: requested 60 MHz cannot be generated exactly; this platform requires 1000 / N MHz for integer N in 8..128; lower: 58.8235294117647 MHz (cpu = 58.8235294117647 in [clocks]); higher: 62.5 MHz (cpu = 62.5 in [clocks]). No synthesis was run; these are clock-generator choices, not timing results.
```

The `peripheral` clock runs the peripheral registers and serial timing. The boot
service sets the UART divider from it, so it can take any accepted rate that the
installed devices allow. A UART bridge requires 100 MHz; for another rate,
`make check` stops with `serial: requires a peripheral clock of 100000000 Hz`.

Your system manifest's `[clocks]` sets the board clocks. To analyze the SoC alone
at the same rate, also set `target_clock_mhz = 20` in your SoC manifest; SoC-level
`make synth`, `make gls` and `make sim APP=...` use that value.
[Handle a clock or timing failure](fpga.md#2-handle-a-clock-or-timing-failure)
explains what to change when timing fails.

### Run a tile on its own clock

Each tile can run on its own clock domain. In your system manifest, add a domain
to `[clocks]` and list one domain per tile in `[socs.mcu]`:

```toml
[clocks]
cpu = 100
peripheral = 100
tile = 50 # Clock for tile 1.

[socs.mcu]
manifest = "duo.toml"
clock = "cpu"
peripheral_clock = "peripheral"
tile_clocks = ["cpu", "tile"] # Tile 0 on cpu, tile 1 on tile.
```

Run `make check configs/system.toml`. Expect `PASS check:`. Tile 1 now reaches
the fabric through a [tile clock crossing](interfaces.md#tile-clock-crossing),
which adds synchronizer edges to each of its memory accesses. Both supplied
fabrics declare `capabilities.paced_line_beats`, which the crossing requires; a
list with the wrong length, or a domain missing from `[clocks]`, fails the check.
The boot service runs on tile 0, so it takes tile 0's clock rate. Every tile
clock must keep running while the SoC resets.

### Run a device on its own clock

A device can run slower or faster than the other peripherals. Install
[DMA](dma.md#add-it-to-your-soc-manifest), then add a domain to `[clocks]` in your
system manifest and name it for the device in `[socs.mcu]`:

```toml
[clocks]
cpu = 100
peripheral = 100
slow = 50 # Clock for the DMA controller.

[socs.mcu]
manifest = "duo.toml"
clock = "cpu"
peripheral_clock = "peripheral"
device_clocks = { dma = "slow" } # Every other device stays on peripheral.
```

Run `make check configs/system.toml`. Expect `PASS check:`. DMA's registers,
interrupt, request lines and bus master port now cross between `slow` and the rest
of the SoC, as [Clocks and reset](interfaces.md#clocks-and-reset) lists, so each
access takes longer. The check rejects a device that has SoC ports, a DMA request
output or `serial_enable`, and the timer, the interrupt controller and the
watchdog, because they work in step with the peripheral clock. Every device clock
must keep running while the SoC resets.

### Share one clock

Domains with the same rate in `[clocks]` become one clock, named after the first
of them, and the parts on it connect without a clock crossing. When the CPU and
peripherals share a clock, a [register stage](interfaces.md#mmio-and-clock-crossing)
adds two clock cycles to each register access, fewer than a crossing adds.
`make check` prints each merge:

```text
Clocks: peripheral and cpu have one rate and share the cpu domain
```

Give the domains different rates to separate them. A SoC with an external
[memory controller](manifests.md#memory-controllers) takes its CPU clock from the
controller, so that domain stays separate from a board clock of the same rate.
To connect the CPU and the peripherals of such a SoC without a crossing, give
`clock` and `peripheral_clock` the same name, as `configs/system_mig.toml` does.

The fabric, RAM and ROM run on `clock`. To run the cores and the memory at
different rates, put the memory's rate on `clock` and every tile on another domain
through `tile_clocks`.

## 7. Change board pins

Your system manifest routes GPIO A's outputs to the LEDs and its inputs to the
switches. To move GPIO A to Pmod JC, delete the `leds` line under `[board.pins]`
and replace the `switches` line with:

```toml
jc = { input = "mcu.gpio_in", output = "mcu.gpio_out", enable = "mcu.gpio_oe" }
```

Run the board build. Expect `PASS check:`, a bitstream and a `PROGRAMMED:` line,
with GPIO A on JC. Firmware sets OUTPUT before enabling each pad through
OUTPUT_ENABLE. [Pmod contacts](fpga.md#pmod-contacts) maps signal bits to contacts.

GPIO A's eight-bit ports use all eight JC pins, so this binding cannot share JC
with the pin lines of the [I2C guide](i2c.md#connect-it-to-board-pins) or the
[peripheral tutorial](integration.md#7-connect-the-board-pin-and-upload), which use slices of JC.
Use those recipes with the supplied pins, or move GPIO A to another connector.
For several devices on one connector, give each pin line its own name and set
`resource` with disjoint `bit` and `width` slices, as your system manifest does for
SPI and QSPI on JA. [Connect signals to board pins](fpga.md#4-connect-signals-to-board-pins)
gives the rules, and [system keys](manifests.md#system) lists the pin fields.
[Edit your hardware](nexys_video_quickstart.md#4-edit-your-hardware) routes the
onboard buttons, and the [QSPI](qspi.md#connect-it-to-board-pins) and
[ADC](adc.md#connect-it-to-board-pins) guides give their pad and converter bindings.

## 8. Add a second SoC

Keep `[socs.mcu]` and append these tables to your system manifest:

```toml
[socs.second]
manifest = "duo.toml"
clock = "cpu"
peripheral_clock = "peripheral"

[uart_bridges.serial]
component = "../source/system/uart_bridge/component.toml"
targets = ["mcu", "second"]
```

In `[board.pins]`, replace the two UART lines and add the second SoC's GPIO A outputs on Pmod JC:

```toml
uart_rx = { input = "serial.rx" }
uart_tx = { output = "serial.tx" }
jc = { output = "second.gpio_out" }
```

The `jc` line uses all eight JC pins, so it cannot share JC with another
recipe's pin lines. Run `make lint configs/system.toml`, then the board build.
Expect two SoCs, each with two harts and private RAM and peripheral state, sharing
the CPU clock and the J13 UART. Both instances read `configs/duo.toml`, so an edit to it changes both.
[Upload to several SoCs](uart_upload.md#3-upload-to-several-socs) sends applications
through the bridge. Separate CPU clocks need separate names and rates in `[clocks]`. The
bridge runs on its targets' peripheral clock, so every target uses the same
`peripheral_clock` at 100 MHz and has a boot service.

To compare a different core in the second SoC, create `local/singlecycle.toml` with:

```toml
extends = "../configs/duo.toml" # Inherit every key from your SoC manifest.
name = "singlecycle" # Output name for this SoC.

[[tiles]] # Replaces the inherited blocks.
count = 2
core = "../source/core_tiles/singlecycle/core.toml"
instruction_cache = "../source/caches/uncached/component.toml" # No caches.
data_cache = "../source/caches/uncached/component.toml"
```

Set `manifest = "../local/singlecycle.toml"` in `[socs.second]` and repeat the
commands. Expect the second SoC to run two uncached Singlecycle harts with the same
map and devices. Edits to `configs/duo.toml` still reach both SoCs.
[Manifest inheritance](manifests.md#paths-and-inheritance) lists the merge rules.

## After a hardware change

Use this table after every recipe. Every system that uses your SoC manifest gets its edits.

| After you change | Redo |
| --- | --- |
| Core, microarchitecture, cache, hart count (`count`), [fabric](glossary.md), memory, devices or DMA request routes | Bitstream, programming, SDK export, firmware build and upload |
| CPU, peripheral, tile or device clocks | Bitstream, programming, SDK export, firmware build and upload |
| Board pins | Bitstream, programming and upload |
| SoC instances or UART routing | Bitstream, programming and upload |
| Application code | Firmware build and upload |
