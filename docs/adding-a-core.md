# Add a core

You will connect a small fetch-only teaching core to Prism, test its [tile](glossary.md) ports and synthesize it alone.

## Before you start

- [The one-tile SoC manifest, `configs/base.toml`](../configs/base.toml)
- [Tile and memory interfaces](interfaces.md)
- [What each manifest decides](build-system.md#manifests)
- [Core manifest keys](manifests.md#core-components)
- [Boot service requirements](#boot-service-requirements)
- [Spike, for the comparison in step 4](verification.md#set-up-spike)
- [Vivado, for step 5](getting-started.md#2-install-the-tools)

## 1. Describe the core

This teaching core executes only NOP.
Any other instruction, and any failed fetch, stops it with a diagnostic flag, so it cannot run C applications.
Create the directories `source/core_tiles/tutorial/rtl/packages`, `source/core_tiles/tutorial/tb` and `source/core_tiles/tutorial/checks`.
Create `source/core_tiles/tutorial/core.toml` with:

```toml
name = "tutorial_core"
dependencies = ["../../contracts/coherence.toml"]
uarch = "rtl/packages/core_uarch_pkg.vh"
isa = "rv32i"
retirement_stream = false
unit_full_sources = true
unit_tests = ["core_tile_tb"]
test_dirs = ["tb"]
include_dirs = ["rtl", "rtl/packages"]
files = ["rtl/packages/core_uarch_pkg.vh", "rtl/core_tile.sv"]

[interfaces]
cache = "prism_cache_fabric_v1"
coherent = "prism_coherent_bus_v1"
report = "prism_retirement_v1"

[entrypoints.tile]
top = "core_tile"
files = ["rtl/core_tile.sv"]

[capabilities]
status = "partial"
xlen = 32
compiler_abi = "ilp32"
evidence = ["rtl/core_tile.sv"]
limitations = ["NOP-only instruction execution; unsupported instructions and fetch errors stop with faulted set.", "No architectural traps, interrupts, data accesses or retirement reporter."]
```

Paths in a component manifest resolve relative to that manifest.
The capabilities describe this limited implementation, and `retirement_stream = false` says that the tile publishes no [retirement records](glossary.md).
[Native ISA and compiler profile](manifests.md#core-components) explains each key.

Create `source/core_tiles/tutorial/rtl/packages/core_uarch_pkg.vh` with:

```systemverilog
`ifndef CORE_UARCH_PKG_VH
`define CORE_UARCH_PKG_VH
package core_uarch_pkg;
    localparam logic [25:0] ISA_EXTENSIONS = 26'd1 << 8;
    localparam string ISA_MARCH = "rv32i";
    localparam string ISA_CUSTOM_EXTENSIONS = "";
endpackage
`endif
```

Prism reads the core's native ISA from this package.
`make check` requires every extension that `isa` requests to be in the native
extension set the package declares (`ISA_MARCH` with its implied extensions and
any `ISA_CUSTOM_EXTENSIONS`), and checks that `ISA_EXTENSIONS` agrees with that
set. It does not execute instructions, so this NOP-only core passes while
declaring RV32I.
A complete core derives these constants from the same package parameters that
its decode and generate blocks use, and its benches and the
[Spike comparison](verification.md#6-compare-programs-with-spike) test what it executes.
Set `ISA_MARCH` to the native RV32 profile and set its single-letter MISA bits
in `ISA_EXTENSIONS`. Declare S and U support with `capabilities.privilege_modes`
when the package sets those bits. Set the X bit when you list custom extensions
in `ISA_MARCH` or `ISA_CUSTOM_EXTENSIONS`. Choose a supported compiler profile
with `isa`, and set `capabilities.compiler_abi` when firmware needs a hard-float
calling convention. The [manifest key reference](manifests.md#core-components)
gives the spelling and default ABI.

## 2. Implement the tile ports

Create `source/core_tiles/tutorial/rtl/core_tile.sv` with:

```systemverilog
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "datapath_report_if.vh"

// Fetch-only NOP teaching tile. Hold each fetch until fabric completion.
// RESET_PC must be word-aligned; errors/unsupported words latch faulted and stop.
module core_tile #(
    parameter int CORE_ID = 0,
    parameter logic [31:0] HART_ID = CORE_ID,
    parameter logic [31:0] RESET_PC = 0
) (
    input logic clk,
    input logic n_rst,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq,
    cache_fabric_if cache_bus,
    coherent_bus_if.cache coherent,
    datapath_report_if.producer report,
    output logic halted,
    output logic flushed
);
    logic [31:0] pc;
    logic [31:0] instruction;
    logic stopped;
    logic faulted;

    assign instruction = pc[2] ? cache_bus.instruction_data[63:32]
                              : cache_bus.instruction_data[31:0];
    assign cache_bus.instruction_read = n_rst && !stopped;
    assign cache_bus.instruction_address = {pc[31:3], 3'b000};
    assign cache_bus.data_read = 1'b0;
    assign cache_bus.data_write = 1'b0;
    assign cache_bus.data_address = '0;
    assign cache_bus.data_write_data = '0;
    assign cache_bus.data_mask = '0;
    assign coherent.request = coherence_pkg::COHERENT_NONE;
    assign coherent.snoop_response = coherence_pkg::SNOOP_MISS;
    assign coherent.snoop_line = '0;
    assign coherent.lock = 1'b0;
    assign coherent.lock_address = '0;
    assign report.retired = '0;
    assign halted = stopped;
    assign flushed = stopped && !cache_bus.instruction_read;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            pc <= RESET_PC;
            stopped <= 1'b0;
            faulted <= 1'b0;
        end
        else if (cache_bus.instruction_read && !cache_bus.instruction_wait) begin
            if (cache_bus.instruction_error || pc[1:0] != 2'b00) begin
                stopped <= 1'b1;
                faulted <= 1'b1;
            end
            else begin
                case (instruction)
                    32'h00000013: begin // addi x0, x0, 0 (nop)
                        pc <= pc + 32'd4;
                    end

                    default: begin
                        stopped <= 1'b1;
                        faulted <= 1'b1;
                    end
                endcase
            end
        end
    end
endmodule
```

The tile holds one instruction request until the [fabric](glossary.md) completes
it and leaves its data channel and report inactive.
[Instruction and data channels](interfaces.md#instruction-and-data-channels)
defines completion and byte masks.
A complete core delivers fabric errors as architectural faults before any
effect of the instruction and follows the [halted and flushed rules](interfaces.md#halted-and-flushed).

## 3. Test the connection

Create `source/core_tiles/tutorial/tb/core_tile_tb.sv` with:

```systemverilog
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "datapath_report_if.vh"
`include "tile_selection.vh"

// Fetch-only core_tile with delayed instruction-response stubs. Checks the
// upper fetch word, unsupported words, reset and fetch errors, with idle data
// and retirement outputs.
// Run: make sim configs/base.toml BENCH=core_tile_tb
module core_tile_tb;
    logic clk = 1'b0;
    logic n_rst = 1'b0;
    logic halted;
    logic flushed;
    cache_fabric_if bus();
    coherent_bus_if coherent();
    assign coherent.shared = 1'b0;
    assign coherent.upgrade_wait = 1'b0;
    assign coherent.lock_wait = 1'b0;
    assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
    assign coherent.snoop_address = '0;
    datapath_report_if #(.LANES(`PRISM_RETIREMENT_LANES)) report();
    always #5 clk = !clk;
    core_tile #(.RESET_PC(32'h80000004)) dut (
        .clk(clk), .n_rst(n_rst), .soft_irq(1'b0),
        .timer_irq(1'b0), .external_irq(1'b0),
        .cache_bus(bus), .coherent(coherent), .report(report), .halted(halted), .flushed(flushed)
    );

    task automatic complete_fetch(input logic [31:0] address,
                                  input logic [63:0] data,
                                  input logic error);
        bus.instruction_data = data;
        bus.instruction_error = error;
        repeat (3) begin
            @(negedge clk);
            assert (bus.instruction_read && bus.instruction_address == address);
            assert (!halted && !flushed);
            assert (!bus.data_read && !bus.data_write && report.retired == '0);
        end
        bus.instruction_wait = 1'b0;
        @(negedge clk);
        bus.instruction_wait = 1'b1;
    endtask

    initial begin
        bus.instruction_wait = 1'b1;
        bus.instruction_error = 1'b0;
        bus.instruction_data = '0;
        bus.data_wait = 1'b1;
        bus.data_error = 1'b0;
        bus.data_read_data = '0;
        repeat (2) @(negedge clk);
        assert (!bus.instruction_read && !halted && !flushed);
        n_rst = 1'b1;
        // RESET_PC 0x80000004 reads the upper NOP; PC 0x80000008 faults on a zero word.
        complete_fetch(32'h80000000, 64'h00000013_00000000, 1'b0);
        complete_fetch(32'h80000008, 64'h00000013_00000000, 1'b0);
        assert (halted && flushed && dut.faulted && !bus.instruction_read);
        n_rst = 1'b0;
        @(negedge clk);
        assert (!halted && !flushed && !bus.instruction_read);
        n_rst = 1'b1;
        complete_fetch(32'h80000000, 64'h00000013_00000000, 1'b1); // addi x0, x0, 0 in the selected upper word
        assert (halted && flushed && dut.faulted && !bus.instruction_read);
        $display("PASS tutorial_core: delayed fetch, upper word, unsupported instruction, reset, error");
        $finish;
    end
    initial begin
        #1000;
        $fatal(1, "tutorial_core timeout");
    end
endmodule
```

Create `source/core_tiles/tutorial/tile.toml` with:

```toml
name = "tutorial"
core = "core.toml"
instruction_cache = false
data_cache = false
```

Both cache keys are `false` because this core declares no `interfaces.instruction`
or `interfaces.data`: its tile drives the fabric directly.
[Direct and cached cores](interfaces.md#direct-and-cached-cores) gives the rules,
including why such a core runs as one tile on the direct fabric.
`configs/base.toml` already has one tile on the direct fabric.
Change its `tile` and `boot_service` lines to:

```toml
tile = "../source/core_tiles/tutorial/tile.toml"
boot_service = false
```

The teaching core does not meet the [boot service requirements](#boot-service-requirements),
so this SoC has no boot service. Run:

```sh
make check configs/base.toml
make lint configs/base.toml
make sim configs/base.toml BENCH=core_tile_tb
```

Expect `PASS check:` with the path of `configs/base.toml`, then lint output
with no `%Warning` or `%Error` lines, then `PASS core_tile_tb: core contract`.
The bench's own `PASS tutorial_core` line is in `core_tile_tb/test.log` under the
directory that the `Output:` line names.

This bench tests the connection. Add each further scenario as a case of this
bench, in its own `core_tile_tb_<case>.svh` file.
Before the core can run software, replace the NOP decoder and add architectural
state, data accesses, traps and interrupts. Once it meets the
[boot service requirements](#boot-service-requirements), restore the
`boot_service = "../boot/service.toml"` line and run the SoC suite:

```sh
make sim configs/base.toml
```

Expect a `PASS` line for each bench and case, a `Summary:` line that counts
skips and coverage warnings, and a final `PASS sim` line with the path of
`configs/base.toml`. [Run your SoC's suite](verification.md#3-run-your-socs-suite)
explains the summary.

## 4. Add retirement reporting

Publish a record for every instruction retirement and trap entry under the
[retirement report contract](interfaces.md#retirement-report), then set
`retirement_stream = true` in `core.toml`.
Carry each instruction's metadata through stalls, and publish surviving
instructions once, in order, with unused lanes clear.
A core that can publish multiple records in one cycle declares its capacity
in `core_uarch_pkg` as an `int` constant of at least 1, for example:

```systemverilog
    localparam int RETIREMENT_LANES = 2;
```

Prism sizes each tile's `report.retired` from this constant. The default capacity
is one record per cycle. The producer decides which lanes are valid and places
valid records in architectural order, from lower to higher lane indices.
The step 3 bench checks that `report.retired` is zero while a fetch waits. When you
add records, change it to check for one record as each NOP retires, and that the
lanes are clear on later waiting cycles.
These records also give [`make benchmark`](verification.md#measure-a-benchmark)
its instruction, cycle and IPC results. Its stall counts read signals inside
your tile and stay `null` until your core manifest declares their probe defines.

The NOP-only core passes the checks in step 3 and can publish a record for each
NOP. It cannot run the linked programs that Prism compares with Spike.
Before you [compare a program](verification.md#compare-one-program) on your own
core, give the core what that program needs:

| Your core needs | C program | Assembly program |
| --- | --- | --- |
| Instructions | Those the compiler emits for `isa`, and WFI | Those in the program, including WFI |
| Zicsr, in `ISA_MARCH` and `isa`, with these CSRs | `mie`, and `mhartid` reading 0 | `mie` |
| Data memory: loads and stores | Yes, for the stack and data | If the program uses it |
| Traps: trap CSRs and a record for each trap entry, and MRET if the handler returns | If the program traps | If the program traps |
| A program bench | `system_tb`, which Prism supplies | Your core's own bench, described below |

Both kinds of program also need your core to do the following:

- Implement every extension that `isa` lists, because the compiler can use any of them.
- Start at `RESET_PC`. The bench loads the program into RAM and sets `RESET_PC`
  to the RAM base, so a comparison needs no boot service.
- Publish every record, with `retirement_stream = true`. With this key, the
  suite includes the cases that need records, and `system_tb` waits for the final
  record.
- Stop at a WFI that executes with `mie = 0` when the simulation has the
  `+FINISH_ON_WFI` plusarg. Publish its record with `halt = 1` and
  `pc_after` = PC + 4, then assert `halted` and, once every store has reached RAM,
  `flushed`. [Halted and flushed](interfaces.md#halted-and-flushed) gives the rules.

The assembly program below, `test_alu_fwd.asm`, uses only ADD, ADDI, BNE, CSRRWI,
ORI and WFI. It uses no data memory. Neither program below traps.

To run an assembly `PROGRAM` on another program bench, set `BENCH`. Without it, the
program runs on the one bench that your core declares as its default:

- In `core.toml`, list the bench in `unit_tests` and its directory in `test_dirs`.
- In `<bench>.toml` beside the bench, set `source` to the bench file. In its
  `[runner]` table, set `program = "assembly"`, `default_assembly = true` and
  `finish_on_wfi = true`. Set `default_assembly` for only one bench in
  `unit_tests`. [Bench keys](manifests.md#bench) describes each key.
- Give the bench a `PROGRAM` parameter. When it is 1, the bench loads the
  `+IMAGE` words at the RAM base and starts the core there. It writes one row for
  each record to `+TRACE` and stops with an error after `+MAX_CYCLES`. After the
  final record, `halted` and `flushed`, it writes RAM to `+DUMP`.

The step 3 bench has no `PROGRAM` parameter, so it cannot run a program.
Singlecycle's [case table](../source/core_tiles/singlecycle/tb/core_tile_tb.toml)
and [program harness](../source/core_tiles/singlecycle/tb/verification_env.sv)
show a complete bench, including the `+TRACE` columns and the `+DUMP` format.

To see both comparisons pass on a supplied core, [set up
Spike](verification.md#set-up-spike), then return `configs/base.toml` to Base and
run them:

```sh
git restore configs/base.toml
make sim configs/base.toml PROGRAM=benchmarks/binary_search.c
make sim configs/base.toml PROGRAM=verification/programs/single_core/test_alu_fwd.asm
```

Expect `PASS system_tb case=binary_search`, then `PASS core_tile_tb case=test_alu_fwd`.
These commands compare the supplied Base core with Spike. They do not test your core.
Once your core meets the requirements, select it as in
[step 3](#3-test-the-connection) and run the two `make sim` commands again.

To prove instructions for every operand value as well, fill `rs1_value` and
`rs2_value` in each record and add a
[`[proof]` table](verification.md#prove-your-own-core).

## 5. Synthesize the core alone

A flat synthesis wrapper lets Vivado measure the core without the SoC around it.
Create `source/core_tiles/tutorial/checks/core_synthesis_top.sv` with:

```systemverilog
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "datapath_report_if.vh"
`include "tile_selection.vh"

// Flat teaching-core boundary for make synth BOUNDARY=core. The instruction
// channel passes through without added latency. The core drives its data
// channel, coherence requests and report inactive, so they stay internal.
module core_synthesis_top (
    input logic clk,
    input logic n_rst,
    output logic instruction_read,
    output logic [31:0] instruction_address,
    input logic instruction_wait,
    input logic instruction_error,
    input logic [63:0] instruction_data,
    output logic halted,
    output logic flushed
);
    cache_fabric_if cache_bus();
    coherent_bus_if coherent();
    datapath_report_if #(.LANES(`PRISM_RETIREMENT_LANES)) report();

    assign instruction_read = cache_bus.instruction_read;
    assign instruction_address = cache_bus.instruction_address;
    assign cache_bus.instruction_wait = instruction_wait;
    assign cache_bus.instruction_error = instruction_error;
    assign cache_bus.instruction_data = instruction_data;

    // Idle responses for the unused data channel and a coherence bus without peers.
    assign cache_bus.data_wait = 1'b1;
    assign cache_bus.data_error = 1'b0;
    assign cache_bus.data_read_data = '0;
    assign coherent.shared = 1'b0;
    assign coherent.upgrade_wait = 1'b0;
    assign coherent.lock_wait = 1'b0;
    assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
    assign coherent.snoop_address = '0;

    core_tile core (
        .clk(clk), .n_rst(n_rst), .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0),
        .cache_bus(cache_bus), .coherent(coherent), .report(report),
        .halted(halted), .flushed(flushed)
    );
endmodule
```

A core with a separate native CPU module wraps that module instead, as
`source/core_tiles/singlecycle/checks/core_synthesis_top.sv` does.
Add this table to the end of `source/core_tiles/tutorial/core.toml`:

```toml
[entrypoints.core_synthesis]
top = "core_synthesis_top"
files = ["rtl/core_tile.sv", "checks/core_synthesis_top.sv"]
```

Step 4 returns `configs/base.toml` to Base. Select the teaching core again by
setting these two lines in that file:

```toml
tile = "../source/core_tiles/tutorial/tile.toml"
boot_service = false
```

Then synthesize it. The `core` [hardware boundary](build-system.md#hardware-boundaries) needs a
one-tile SoC, and `PLATFORM` names the board that supplies the FPGA part:

```sh
make synth configs/base.toml BOUNDARY=core PLATFORM=nexys_video
```

Expect an `Estimated core frequency:` line, then an `Outputs:` line naming the
directory that holds `utilization.rpt` and `timing_summary.rpt`.

[Gate-level simulation](verification.md#8-compare-a-netlist-with-rtl) (GLS) runs
a program on your core's RTL and on its netlist. The NOP-only core cannot run the
supplied GLS programs. They need the instructions, Zicsr, data memory and WFI
stop that [step 4](#4-add-retirement-reporting) lists, and one more feature each:

| `BOUNDARY` | What you declare and write | Program also uses |
| --- | --- | --- |
| `soc` | Nothing more | UART registers |
| `tile` | Nothing more | `mscratch` |
| `core` | `[entrypoints.core_synthesis]`, `[entrypoints.core_gate_level]` and its bench | `mscratch` |

`make gls` without `BOUNDARY` runs simulation cases. `gls_scope` in a bench's
`[runner]` table selects the netlist that its cases use. The supplied benches use
`"soc"` for C programs, and `"tile"` or `"core"` for assembly programs. `"core"` also
needs the `core` row above. Tile and core comparisons run the program in that
netlist's gate-level bench, not in the bench that declares the case.

In suite runs, Prism prints `SKIP` and compares nothing when the bench does not set
`gls_scope` or your core does not support the one it sets; an explicit `BOUNDARY`,
`BENCH`, `CASE` or `PROGRAM` that skips every selected case fails. The bench's `[runner]` table also needs
`program = "c"` or `program = "assembly"`. A case on a C bench needs
`case = "program"`, or the name `program` when it omits `case`. Every case needs one
RAM program that the runner builds, with no image override, bench or case
parameters, memory settings or plusargs other than `FINISH_ON_WFI`.

`unchecked_memory` needs one hart, Zicsr and `retirement_stream = true`. Its program
also reads `mcycle`, so your core needs that CSR as well as the ones that step 4
lists for C programs.

In `[entrypoints.core_gate_level]`, set `top` to the [bench](glossary.md) module
and list its sources in `files`, with exactly one file named `<top>.sv`. Set
`boundary = "same_cycle"` when the bench answers the core in the same cycle; it
then needs `NETLIST=functional` or `NETLIST=routed`. The default is `registered`.
The bench connects the `core_synthesis` top to two modules that Prism compiles
with it. `gate_level_harness` drives the clock and reset and records the outputs,
and `gate_level_memory` loads `+IMAGE`. The bench tells the harness when the core
has stopped and flushed, then writes that memory to `+DUMP`.
When your wrapper has report ports, connect them to the low bits of `observed` and set
`RETIRED_W` to their width, so that the report says whether records were compared.
The teaching wrapper has no data or report ports, and its core starts at address 0.
Add the data ports, and the report ports when your core publishes records. GLS
programs run from RAM, so set the core's reset address in the wrapper to
`memory_map_pkg::RAM_BASE`. Singlecycle's
[wrapper](../source/core_tiles/singlecycle/checks/core_synthesis_top.sv) and
[gate-level bench](../source/core_tiles/singlecycle/checks/core_synthesis_top_tb.sv)
are complete examples.

If your core meets these requirements, run GLS while `configs/base.toml` still
selects it. Skip this command for the NOP-only core:

```sh
make gls configs/base.toml BOUNDARY=core NETLIST=functional PLATFORM=nexys_video
```

Whether or not you ran GLS, return `configs/base.toml` to the supplied version:

```sh
git restore configs/base.toml
```

The `make gls configs/base.toml` commands in
[Compare a netlist with RTL](verification.md#8-compare-a-netlist-with-rtl) now
test the supplied Base core, not yours.

## Add an upstream core

Connect a pinned RV32 core to Prism through a tile adapter and run its bench.
The adapter in these steps connects to the fabric directly, so the core runs as one
tile on a fabric without a tile array, such as the direct fabric, in a SoC without DMA.
A core whose manifest declares both channel interfaces, as Hazard3's and SERV's do, can
use cache components with matching interfaces. To run in a tile array or share a SoC with
DMA, the core and its data cache must also declare the same `interfaces.coherent`.
[Direct and cached cores](interfaces.md#direct-and-cached-cores) gives the rules.

### Before you start

- [Tools](getting-started.md#2-install-the-tools)
- [The teaching core above](#1-describe-the-core)
- [Tile ports](interfaces.md#tile-ports)
- [Core manifest keys](manifests.md#core-components)
- [Git submodules](https://git-scm.com/docs/git-submodule)

### 1. Pin the upstream source

Prism builds the commit that the parent repository's index records for the
submodule path. Set `UPSTREAM_URL` to the core's Git repository URL and
`REVISION` to the commit you want to build. From the Prism repository root, run:

```sh
git submodule add "$UPSTREAM_URL" source/core_tiles/upstream_example/upstream
git -C source/core_tiles/upstream_example/upstream checkout --detach "$REVISION"
git add source/core_tiles/upstream_example/upstream
```

Commit the submodule entry with `.gitmodules` so other checkouts can initialize
the same source. Expect step 5's `make check` to find the source; while it is
missing, Prism stops with `initialize the submodule with` and the command to run.

### 2. Describe the core

Create `source/core_tiles/upstream_example/core.toml` with:

```toml
name = "upstream_example"
dependencies = ["../../contracts/coherence.toml"]
uarch = "rtl/packages/core_uarch_pkg.vh"
isa = "rv32i"
retirement_stream = false
unit_full_sources = true
unit_tests = ["core_tile_tb"]
test_dirs = ["tb"]
include_dirs = ["rtl", "rtl/packages"]
files = ["rtl/packages/core_uarch_pkg.vh", "rtl/core_tile.sv"]

[vendor]
submodule = "upstream"
hdl = "src"
files = ["processor.sv"]
include_dirs = ["."]

[interfaces]
cache = "prism_cache_fabric_v1"
coherent = "prism_coherent_bus_v1"
report = "prism_retirement_v1"

[entrypoints.tile]
top = "core_tile"
files = ["rtl/core_tile.sv"]

[capabilities]
status = "partial"
xlen = 32
compiler_abi = "ilp32"
evidence = ["rtl/core_tile.sv"]
limitations = ["Prism retirement reporting is inactive."]
```

Set `vendor.hdl` to the directory inside the submodule that holds the core's HDL;
`vendor.files` and `vendor.include_dirs` resolve inside it. List the compilation
units in order, or name a compatible upstream file list with `vendor.file_list`
in place of `vendor.files`. Prism adapter sources go in the component's `files`
and tile entry point. Use the native package and compiler profile for your CPU.
Declare the capabilities your adapter implements, including its interrupt
inputs, fault handling and MMIO behavior. Set `retirement_stream = true` once the
adapter publishes the records Prism requires.
Builds copy `[vendor]` sources unmodified from the pinned commit, so edits in the
submodule's working copy have no effect. In a build with other upstream cores,
Prism may compile a [renamed copy](manifests.md#core-components) in which each
upstream module has a prefix; write the upstream names in your adapter, and Prism
renames them there too. [Vendor keys](manifests.md#core-components) describe each
setting.

### 3. Write the tile adapter and bench

Write the adapter at `source/core_tiles/upstream_example/rtl/core_tile.sv` with the
ports of [Implement the tile ports](#2-implement-the-tile-ports), replacing the
teaching decoder with an instance of your CPU. Create
`source/core_tiles/upstream_example/rtl/packages/core_uarch_pkg.vh` from the
package in [Describe the core](#1-describe-the-core), with ISA constants for
your CPU. Write the bench at
`source/core_tiles/upstream_example/tb/core_tile_tb.sv`, following
[Test the connection](#3-test-the-connection), and adapt it to your CPU's
program and completion signals.

This adapter connects to the fabric directly: it converts each CPU transaction
to aligned beats and returns data or faults on the completion edge, under the
[channel contract](interfaces.md#instruction-and-data-channels).
Hazard3's [AHB bridge](../source/core_tiles/hazard3/rtl/ahb_to_blocking.sv)
is an example that captures the AMBA AHB address and data phases.

Make the bench check that requests stay stable through waits, that each request
completes once and that the CPU receives the matching result.

### 4. Select the tile

Create `source/core_tiles/upstream_example/tile.toml` with:

```toml
name = "upstream_example"
core = "core.toml"
instruction_cache = false
data_cache = false
```

Both cache keys are `false` because the step 3 adapter connects to the fabric
directly. A core without `interfaces.instruction` and `interfaces.data` cannot
take cache components; `make check` rejects a tile that names one.

In `configs/base.toml`, change the `tile` and `boot_service` lines to:

```toml
tile = "../source/core_tiles/upstream_example/tile.toml"
boot_service = false
```

Keep `boot_service = false` until the core meets the
[boot service requirements](#boot-service-requirements).

### 5. Check the connection

```sh
make check configs/base.toml
make lint configs/base.toml
make sim configs/base.toml BENCH=core_tile_tb
```

Expect `PASS check:` with the path of `configs/base.toml`, lint output with no
`%Warning` or `%Error` lines, and `PASS core_tile_tb: core contract`.
When you finish, run `git restore configs/base.toml`.

## Boot service requirements

The boot service that `boot_service = "../boot/service.toml"` selects loads
applications over UART and runs them. `make check` accepts it only when:

| Requirement | Where you set it |
| --- | --- |
| Native Zicsr and Zifencei | `ISA_MARCH` in the core's package |
| `capabilities.mmio = "implemented"` | Core manifest |
| `"prism_ram_upload_v1"` in `capabilities.validated_execution_contracts` | Core manifest |
| A UART with `prism_uart_registers_v1` registers at the `uart` region, with `rx` and `tx` ports | Your SoC manifest |

The boot service writes an application to RAM, runs FENCE and FENCE.I, and jumps
to it. List `prism_ram_upload_v1` once you have checked that your core executes
code written to RAM this way. Until the core meets every requirement, set
`boot_service = false` in your SoC manifest.
