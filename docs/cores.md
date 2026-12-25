# Choose or modify a core

Choose a core for your SoC, then add a NOR instruction to the Base core.

## Before you start

- [Your SoC manifest, `configs/duo.toml`](../configs/duo.toml)
- [Choose ISA extensions](configuration.md#1-choose-isa-extensions)
- [Change the core](configuration.md#2-change-the-core)
- [Verification tools](verification.md#before-you-start)

## Choose a core

| Core | Execution | ISA options | Tiles and fabric |
| --- | --- | --- | --- |
| Base | Five-stage pipeline, single issue | RV32I or RV32E; optional M, A and C; Zicsr and Zifencei | Several tiles on `atomic_snoop`, or one tile on `direct` |
| Singlecycle | One instruction at a time | RV32I or RV32E; optional A and C; Zicsr and Zifencei | Like Base |
| Minor | Four-stage in-order pipeline modelled on gem5's MinorCPU, up to two instructions per cycle | RV32I or RV32E with C; optional M; Zicsr and Zifencei | Several tiles on `atomic_snoop`, or one tile on `direct` |
| Hazard3 | Pinned upstream pipelined CPU with PMP and optional U mode | Configurable RV32I/E, M, A, C, B and [Z extensions](hazard3.md#native-cpu-reference) | Like Base |
| SERV | Pinned upstream bit-serial CPU, 1 or 4 operand bits per clock | RV32I; Zicsr and Zifencei | Like Base |

One tile array can mix Base, Singlecycle, Hazard3 and SERV, one per slot; software uses the ISA every
slot implements ([Configuration](configuration.md#3-change-the-tile-count-or-fabric)).

Each tile runs one [hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts); slot n is hart n.
The interactive datapath pages show each core's structure:
[Base](https://nabudahab.github.io/Prism-Docs/#/architecture/datapath/base), [Singlecycle](https://nabudahab.github.io/Prism-Docs/#/architecture/datapath/singlecycle) and [Hazard3](https://nabudahab.github.io/Prism-Docs/#/architecture/datapath/hazard3).

To switch cores, point the `tile` line of your SoC manifest at a supplied tile
manifest, such as `source/core_tiles/singlecycle/tile.toml`;
[Change the core](configuration.md#2-change-the-core) gives the recipe.
The tile manifest connects the core to instruction and data caches or to uncached
transports, and every supplied combination runs the [boot service](glossary.md).

The supplied Base core requests RV32IMAC (`isa = "rv32imac_zicsr_zifencei"` in
`source/core_tiles/base/core.toml`), and `configs/duo.toml` runs two Base tiles on
the `atomic_snoop` fabric. To change the ISA, edit that `isa` line in place, as
[Choose ISA extensions](configuration.md#1-choose-isa-extensions) shows, and run
`git restore source/core_tiles/base/core.toml` when you finish.

Singlecycle is a compact single-cycle design for repeating a core across tiles.
One instruction occupies the core at a time, and a stalled fetch or data access
holds that instruction until the transfer completes. Its supplied tile uses RV32I
and two uncached transports, so every tile fetches across the shared fabric and
throughput depends on the fabric and workload. Account for
[interrupt-controller capacity and per-hart stacks](configuration.md#3-change-the-tile-count-or-fabric) when sizing an array.

Each Minor hart publishes up to two retirement records per cycle. [Use Minor](minor.md)
covers the supplied one-tile SoC, a two-hart program and the pipeline settings.

SERV is the smallest supplied core. It takes many clocks per instruction, and its supplied tile
uses two uncached transports. [Use SERV](serv.md) installs its source and selects its datapath width.

Hazard3 has no Prism retirement records; [Hazard3](hazard3.md) gives its source
and connection. The rest of this section applies to Base and Singlecycle.
Both provide machine traps, interrupts, MRET and WFI.
With [E](configuration.md#choose-i-or-e) they expose x0–x15 and trap instructions
that read or write x16–x31.
Both use the [shared register file](interfaces.md#register-file): Base
clears the registers at reset, and Singlecycle keeps them across reset.
With [C](configuration.md#compressed-instructions) they accept the 16-bit
encodings; [Compressed instructions](#compressed-instructions) describes how Base fetches them.
Both execute LR/SC and the AMOs when their ISA includes [A](configuration.md#atomic-instructions);
Base keeps them atomic against other tiles.

## Modify the Base core

This example adds register-register NOR: `rd = ~(rs1 | rs2)`.
It uses custom-0 opcode `0x0b`, `funct7 = 0` and `funct3 = 0`.
The edits change Base in every SoC that uses it, including `configs/duo.toml`
and `configs/base.toml`. [Restore the supplied core](#5-restore-the-supplied-core)
when you finish. The [editor setup](development.md) gives SystemVerilog navigation
across these files.

### 1. Add the encoding and ALU operation

In `source/core_tiles/base/rtl/packages/core_uarch_pkg.vh`, add inside the package, after `ISSUE_LANES`:

```systemverilog
  localparam logic [6:0] NOR_OPCODE = 7'h0b;
```

In the same package, replace the `ISA_EXTENSIONS` comment and assignment so MISA advertises the custom instruction:

```systemverilog
    // MISA.A/C/E/I/M/X are bits 0/2/4/8/12/23; X marks a non-standard extension.
    localparam logic [25:0] ISA_EXTENSIONS = 26'(A_EXTENSION) | (26'(C_EXTENSION) << 2) |
        (E_EXTENSION ? (26'd1 << 4) : (26'd1 << 8)) | (26'(M_EXTENSION) << 12) | (26'd1 << 23);
```

Below it, replace the `ISA_CUSTOM_EXTENSIONS` line so the ISA description names the instruction:

```systemverilog
    localparam string ISA_CUSTOM_EXTENSIONS = "xnor";
```

In `source/core_tiles/base/rtl/pipeline/units/csr_file.sv`, replace the `unsupported_extensions` comment and block so the MISA mask permits X:

```systemverilog
    // MISA.A/C/E/I/M/X are bits 0/2/4/8/12/23; exactly one integer base must be present.
    if (!(EXTENSIONS[8] ^ EXTENSIONS[4]) || |(EXTENSIONS & ~26'h0801115)) begin : unsupported_extensions
        $error("Base EXTENSIONS requires exactly one of I or E, with optional M, A, C and custom NOR");
    end
```

In the ALU operation enum in `core_uarch_pkg.vh`, add after `ALU_XOR`:

```systemverilog
    ALU_NOR     = 4'b1000,
```

In `source/core_tiles/common/rtl/pipeline/units/alu.sv`, add this ALU case:

```systemverilog
            ALU_NOR: begin
                aluif.port_out = ~(aluif.port_a | aluif.port_b);
            end
```

In `source/core_tiles/base/rtl/pipeline/units/control.sv`, add this opcode case before `RTYPE`:

```systemverilog
            NOR_OPCODE: begin
                illegal_instruction = cif.instruction.r.funct7 != 7'h00 ||
                    cif.instruction.r.funct3 != 3'b000;
                cif.control.read_rs1 = 1'b1;
                cif.control.read_rs2 = 1'b1;
                cif.control.alu.op = ALU_NOR;
                cif.control.writeback.source = ALU_OUT;
                cif.control.writeback.write = 1'b1;
            end
```

The source-register flags describe what the instruction reads.

IF marks the source registers one stage earlier, from the opcode alone, so that ID's dependency check and forwarding start from registers.
In `source/core_tiles/base/rtl/packages/datapath_packets_pkg.vh`, add `NOR_OPCODE` to the first case of `source_use`:

```systemverilog
            RTYPE, STYPE, BTYPE, AMO, NOR_OPCODE: begin
```

The exception path suppresses effects for reserved function fields.
NOR follows the ordinary integer-result path; an operation with a different latency needs its own stage controls.

### 2. Test decode and execution

In `source/core_tiles/base/tb/units/control_tb_control_exception.svh`, the
`control_exception` case of `control_tb`, add these checks after the first EBREAK check. Its `check` task verifies the
exception flag, cause and trap value. It also checks that a fault suppresses
all ordinary controls.

```systemverilog
            check(32'h0020818b, 0, 0, 0); // nor x3, x1, x2
            assert (cif.control.read_rs1 && cif.control.read_rs2 &&
                cif.control.alu.op == ALU_NOR && cif.control.writeback.write &&
                cif.control.writeback.source == ALU_OUT);
            check(32'h0220818b, 1, 8'd2, 32'h0220818b); // NOR with reserved funct7 = 1
            check(32'h0020918b, 1, 8'd2, 32'h0020918b); // NOR with reserved funct3 = 1
            check(32'h0020800b, 0, 0, 0); // nor x0, x1, x2
            assert (!cif.control.writeback.mem_forwardable);
```

Run the decoder bench against your modified Base core:

```sh
make lint configs/base.toml
make sim configs/base.toml BENCH=control_tb
```

Expect lint output with no `%Warning` or `%Error` lines, then `PASS control_tb: core contract`.
The bench's own `PASS: control_tb: every directed case` line is in
`control_tb/test.log` under the directory that the `Output:` line names.
The next step exercises the ALU result and its dependent instruction through the tile.

### 3. Execute NOR through the tile

Create `verification/programs/custom_nor.S` with:

```asm
auipc x5, 0  # _start is the first word of RAM
li x1, 0x0f
li x2, 0xf0
.insn r 0x0b, 0, 0, x3, x1, x2  # nor x3, x1, x2
addi x4, x3, 1
sw x4, 0x100(x5)
csrwi mie, 0
wfi
```

This tutorial runs the program as an RTL-only case, which checks completion and
final RAM without a Spike comparison. Create `local/custom_nor.toml` with:

```toml
source = "../source/core_tiles/base/tb/pipeline/core_tile_tb.sv"
case = "custom_nor"

[[cases]]
name = "custom_nor"
plusargs = ["FINISH_ON_WFI"]
[[cases.programs]]
name = "program"
source = "../verification/programs/custom_nor.S"
reference = false # RTL-only: the reference model has no custom NOR.
```

Run:

```sh
make sim configs/base.toml BENCH=local/custom_nor.toml
```

Expect a line starting `RTL completed: 8 instructions` and `PASS core_tile_tb case=custom_nor`.
The final RAM dump, `rtl.hex` in the directory that the `RTL simulation completed. Artifacts:` line names,
holds one word per line starting at the RAM base. Line 65 (RAM offset `0x100`) must contain `ffffff01`.
This checks both the dependent instruction and the store, beyond decode alone.

### 4. Check standard instructions against Spike

Run the standard-instruction test after changing shared decode or ALU logic.
This assembly comparison runs on the single-tile `core_tile_tb` bench, so run it on `configs/base.toml`:

```sh
make sim configs/base.toml PROGRAM=verification/programs/single_core/test_alu_fwd.asm
```

Expect `PASS core_tile_tb case=test_alu_fwd` once the [retirement records](glossary.md)
and final RAM match Spike.
To compare the custom instruction too, add NOR to Spike by following its
[procedure for a new instruction](https://github.com/riscv-software-src/riscv-isa-sim#simulating-a-new-instruction).
For a C workload, follow [Compare one program](verification.md#compare-one-program).
To search for a short program that the core executes wrongly, [prove its instructions](verification.md#prove-a-cores-instructions).

### 5. Restore the supplied core

Return the edited files to the supplied Base core:

```sh
git restore source/core_tiles/base/rtl/packages/core_uarch_pkg.vh \
    source/core_tiles/base/rtl/pipeline/units/csr_file.sv \
    source/core_tiles/common/rtl/pipeline/units/alu.sv \
    source/core_tiles/base/rtl/pipeline/units/control.sv \
    source/core_tiles/base/rtl/packages/datapath_packets_pkg.vh \
    source/core_tiles/base/tb/units/control_tb_control_exception.svh
```

This returns every SoC to the supplied Base core. `verification/programs/custom_nor.S`
and `local/custom_nor.toml` stay until you delete them.

## How Base executes an instruction

Base holds instructions between IF, ID, EX, MEM and WB. The
[interactive Base datapath](https://nabudahab.github.io/Prism-Docs/#/architecture/datapath/base) shows the stages and the signals between them.

| Stage | Work |
| --- | --- |
| IF | PC, instruction-cache lookup, 16-bit parcel alignment with C, branch prediction, source-register predecode |
| ID | Decode of both instruction widths, register and CSR reads, hazard detection, forwarding selection, PC-relative target |
| EX | ALU with forwarded operands, CSR write value, branch resolution, alignment and LR/SC address faults, data-cache probe, divide, multiply product |
| MEM | Data-cache access, FENCE issue, FENCE.I maintenance, multiply half selection, divide sign correction, trap entry, atomic line lock and AMO ALU |
| WB | Register and CSR writes, and one retirement record per instruction, including MRET |

WB forwards its departing GPR value to both decode read ports. EX takes results
from MEM and WB. Load, multiply, divide and atomic results forward only from WB,
so an immediately dependent instruction waits one bubble.
Ordinary instructions can retire every cycle.

During an instruction-fetch miss, the instruction in IF/ID still advances to
ID/EX when its dependencies and the downstream stages allow. IF/ID then stays
empty until the fetch completes, while older instructions continue.

A fault found in IF, ID or EX travels with its instruction to MEM, and MEM takes the trap, so every older instruction has finished its memory access first.
Instructions fetched behind the faulting one have no effect and are discarded at entry.
Accepted traps update CSRs and redirect fetch to the committed `mtvec` on the same edge.
MRET drains through WB and retires once on its status-update and redirect edge.
Without C, a taken branch to a misaligned target produces a precise exception and suppresses its link-register write.
[datapath.sv](../source/core_tiles/base/rtl/pipeline/datapath.sv) holds the stage rules beside the code.

### Branch prediction

[Choose the direction policy and target table](configuration.md#choose-base-branch-prediction)
independently. The default is a bimodal predictor with 16 two-bit counters
and 16 untagged targets. EX corrects wrong directions and targets when the
instruction advances. JALR always redirects in EX.

| `PREDICTOR` | Conditional branch | JAL |
| --- | --- | --- |
| `"none"` | Fall through | Fall through |
| `"always_taken"` | Take every offset | Take |
| `"btfnt"` | Take negative offsets, fall through otherwise | Take |
| `"bimodal"` | Use the counter once trained, otherwise use `"btfnt"` | Use the counter once trained, otherwise take |

The [branch history table (BHT)](glossary.md#prism-terms) indexes counters by the low word-address bits.
The first resolved branch or JAL sets the counter just above or below the
midpoint to match the outcome. Taken increments it and untaken decrements it.
The counter saturates at either end. Its high bit predicts taken. Branches
at the same index share the counter even when their targets have different tags.

The [branch target buffer (BTB)](glossary.md#prism-terms) stores the aligned destination of each resolved
branch or JAL, including untaken branches. With `"untagged"`, another PC at the
same word index can use that destination. With `"pc_tagged"`, the full PC must
match. A miss or `"off"` uses the current instruction's PC plus its signed
offset. The adder therefore remains in the fetch path with either BTB mode.
With `"none"`, fetch always advances sequentially and builds neither table.

Reset makes both tables cold. A result becomes visible one rising edge
after it leaves EX. With C, c.beqz and c.bnez follow the conditional rules,
and c.j and c.jal follow JAL. Two parcels in a word share an index.
The PC tag distinguishes them and a stored target keeps bit 1.

### Compressed instructions

With C, IF fetches one aligned 32-bit word per lookup and delivers one 16- or
32-bit instruction from it. The fetch PC can point at either half of the word.
A 32-bit instruction that starts in the upper half continues in the next word.
When IF reaches that instruction sequentially, it keeps the upper half of the
current word and looks up the next word in the following cycle, so the
instruction costs no extra cycle. After a redirect to such an instruction, IF
spends one lookup collecting its first half.

ID decodes both widths: the 16-bit decoder in `source/core_tiles/common/compressed_control`
runs beside the 32-bit decoder. A 16-bit instruction links PC+2.
A fetch access fault sets MEPC to the instruction's PC and MTVAL to the PC of the
half that failed: PC, or PC+2 when the second half of a straddling instruction fails.
An illegal 16-bit encoding reports that encoding in MTVAL; C.EBREAK, like EBREAK,
reports zero. MEPC keeps bit 1.

### Multiply and divide

With M enabled, multiply computes a 64-bit product in EX and chooses its half in MEM.
Independent multiplies issue each cycle; an immediate dependent instruction waits one bubble.
With the default `DIV_BITS = 3`, division processes three quotient bits per iteration and holds EX until its result can advance.
With MEM available, a fresh divide takes 2–12 EX cycles, including divide by zero. A reused result leaves EX after one cycle.
Signed overflow and zero divisors produce the RISC-V results without a trap.
Adjacent divides with identical operands and signedness can reuse both quotient and remainder when the first destination changes neither operand.
An immediate consumer still waits one bubble after the divide leaves EX.

### Interrupts, WFI and instruction synchronization

Interrupt priority is lost write-back, external, software, then timer.
The source device or handler clears the pending cause.
WFI resumes when a locally enabled source becomes pending, independently of global MIE.
Use [firmware interrupt handlers](firmware.md#3-handle-interrupts) for applications.

### Non-blocking FENCE

An ordinary FENCE leaves MEM after all older data accesses complete at the core port.
Base keeps one pending clean request until the data cache acknowledges it and the core
releases the request for a cycle. FENCE can retire while that clean is in progress.
Fetch, arithmetic and branches can proceed, including a branch redirect.
The first younger load, store, atomic operation or fence waits in EX.
Base issues instructions in order, so instructions behind that waiting instruction also wait.
SYSTEM instructions and trap and interrupt entry wait for the clean to finish.

For example, in `fence rw,rw`, `addi x5,x5,1`, `lw x6,0(x7)`, the ADDI can retire
during the clean. The load waits until the cache can accept its probe.
[Memory ordering](https://docs.riscv.org/reference/isa/v20260120/unpriv/rv32.html#fence)
lets a core impose stronger ordering than the predecessor and successor masks request.
Base orders all data accesses across an ordinary FENCE.

FENCE.I holds MEM through the data clean and instruction-cache invalidation.
It discards younger instructions and fetches its successor again.
See [memory visibility](memory.md#caches-and-visibility) before executing code written into RAM.

### CSRs

Unknown CSR addresses and writes to read-only CSRs trap.
`cycle` and `instret` alias machine counters.
A CSR instruction, MRET, WFI, ECALL or EBREAK waits in decode until every older instruction has retired, taking up to three cycles when the older stages can advance every cycle. A divide, a waiting memory access or a pending fence clean can extend that wait.
A CSR read therefore returns committed state, and an `instret` read includes every older retirement.
A counter write suppresses its own implicit increment.
The instruction after a write to `mstatus`, `mie` or `MWBERR` waits in decode until that write commits, so an interrupt the write enables is taken first.
`mstatush`, `mcounteren`, `menvcfg(h)`, `mcountinhibit`, `mvendorid`, `marchid`, `mimpid` and `mconfigptr` read zero; `mhartid` reads the tile's hart ID.
`MWBERR` at `0x7c0` records lost write-backs; see [memory errors](memory.md#memory-errors).
Use the [CSR file](../source/core_tiles/base/rtl/pipeline/units/csr_file.sv) for reset values and write masks.

### Hardware event counters

[Enable event counters](configuration.md#enable-base-event-counters) to read
four custom machine CSRs from firmware. Each hart starts at zero on reset.
Read twice and subtract as unsigned 32-bit values to handle one wrap.
Events can overlap. A request can wait while an older instruction retires.

| CSR | Counts |
| --- | --- |
| `0xfc0` | Conditional branches, JAL and JALR resolving in EX, including untaken branches |
| `0xfc1` | EX redirects for wrong direction or target and every JALR |
| `0xfc2` | Cycles with an instruction request awaiting a hit or fault |
| `0xfc3` | Cycles with a data request awaiting a hit or fault, including MMIO |

For example, `csrr a0, 0xfc1` reads the redirect count. With counters off,
all four addresses trap. Writes always trap. Use RTL simulation for firmware
that reads these custom addresses because the Spike comparison lacks them.

## How Base executes atomics

On both Base and Singlecycle, LR.W, SC.W and the AMOs take their address from rs1
without an offset; it must be word aligned. A misaligned LR.W raises a
load-misaligned trap and a misaligned SC.W or AMO raises a store-misaligned trap,
before any access. Every atomic also needs an address in installed RAM, the first
[`ram_bytes`](memory.md#memory-map-rules) bytes of the RAM window. Elsewhere,
including MMIO and ROM, LR.W raises a load access fault, and SC.W and the AMOs
raise a store access fault, whether or not the hart holds a reservation; each
faults before any access and leaves the reservation unchanged. An access error on LR.W's read raises a load
access fault; one on SC.W's write or on either AMO access raises a store access fault.

Decode and EX treat them as loads and stores, and MEM performs them.
LR.W reads the word and reserves its block when it leaves MEM. Like a load's result, an
atomic's rd value reaches a dependent instruction from WB.

An AMO or an SC first locks the cache line that holds its word through the D-cache's
lock, defined by the [data-channel contract](interfaces.md#core-and-cache-channels).
Other requesters' data accesses to that line, except write-backs, wait; instruction
fetches and traffic to other lines continue. An AMO then reads the word and writes a new value: the AMO ALU in MEM
combines the old word with rs2 for add, XOR, AND, OR, minimum and maximum, and
AMOSWAP writes rs2 without it. rd receives the old word. SC.W writes rs2 only while
the reservation covers its address after the lock takes effect, then writes 0 to rd;
otherwise it makes no access and writes 1 to rd. An AMO or a
successful SC holds MEM until the cache completes the locked write. A later
refill or write-back failure is reported through the [memory error path](memory.md#memory-errors).
LR uses the ordinary load path. Older stores to unrelated words can still be
queued when LR completes. Base uses the same control sequence for every setting
of the `aq` and `rl` bits.

The reservation covers the naturally aligned block of
[`RESERVATION_BYTES`](configuration.md#atomic-instructions) bytes that holds the
LR's word, one word by default. SC.W ends it whether or not it writes. Another
requester's lookup of a line that overlaps the block, whether it reads or writes,
also ends it. It survives this hart's own stores, traps and MRET.

## How Singlecycle executes atomics

Singlecycle's atomics stay atomic against other harts and bus masters, so its
core manifest declares `shared_memory_atomics` and A works in a tile array,
beside tiles of any core.

Singlecycle follows the address, alignment and fault rules in
[How Base executes atomics](#how-base-executes-atomics). LR.W reads the word and
reserves the naturally aligned block of `RESERVATION_BYTES` bytes that holds it.
SC.W writes rs2 only while the reservation covers its address, then writes 0 to
rd. Without that reservation it makes no access and writes 1 to rd. Every retired
SC.W ends the reservation; the reservation survives this hart's stores, traps and MRET.

On `atomic_snoop`, another requester's lookup of a cacheable line clears an
overlapping reservation. An SC.W that holds a reservation takes the line lock,
checks the reservation again under the lock and holds the lock until its write
reaches the line. An SC.W without a reservation fails at once.

An AMO takes the line lock before reading the word. It writes the ALU result
of the old value and rs2 as a second access, holds the lock until that write
reaches the line, and writes the old value to rd. An interrupt waits until the AMO
retires. The aq and rl bits need no action because each access completes before
the next instruction starts. The [data-channel rules](interfaces.md#core-and-cache-channels)
define the line lock.

## Base source reference

| Change | File |
| --- | --- |
| Decode | `source/core_tiles/base/rtl/pipeline/units/control.sv` |
| Stage control | `source/core_tiles/base/rtl/pipeline/datapath.sv` |
| Forwarding and stalls | `source/core_tiles/base/rtl/pipeline/units/{forwarding,hazard}.sv` |
| ISA and microarchitecture settings | `source/core_tiles/base/core.toml` |
| Encodings and package implementation | `source/core_tiles/base/rtl/packages/core_uarch_pkg.vh` |
| Cache geometry | `[microarchitecture]` in the chosen cache's `source/caches/*/component.toml` |
| Retirement output | `source/core_tiles/base/rtl/observation/datapath_reporter.sv` |
