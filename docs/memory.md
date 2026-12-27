# Configure memory and a fabric

Move a peripheral region in the [memory map](glossary.md), choose how coherent caches share lines, connect a [tile](glossary.md) to storage through a [fabric](glossary.md) you write, and use small memories in RTL that every supported FPGA architecture builds.

## Before you start

- [Your SoC manifest, `configs/duo.toml`](../configs/duo.toml)
- [The supplied memory map, `source/soc/memory.toml`](../source/soc/memory.toml)
- [Memory interfaces](interfaces.md)
- [Cores](cores.md#choose-a-core)

## Move a peripheral region

`configs/duo.toml` and `configs/base.toml` both name the supplied memory map,
`source/soc/memory.toml`. To move GPIO B, change its line inside `[mmio.regions]` to:

```toml
gpio_b = { base = 0x40012000, bytes = 0x1000, registers = "peripherals/gpio/component.toml" }
```

Run:

```sh
make check configs/duo.toml
make lint configs/duo.toml
```

Expect `PASS check:` and lint output with no `%Warning` or `%Error` lines.
Expect `prism_memory_map.h`, in the directory that the `Generated inputs:` line
names, to define `PRISM_GPIO_B_BASE` as `0x40012000`. That header lists the map's
address reservations, so it defines GPIO B although `configs/duo.toml` does not
install it. The `prism_memory_map.h` that `make sdk` writes for applications names
only installed devices; it defines `PRISM_GPIO_B_BASE` once your SoC manifest
[installs](configuration.md#add-a-device) a `gpio_b` device.
Follow [the rebuild table](configuration.md#after-a-hardware-change) so firmware
and hardware use the same addresses.
The supplied SoCs use this map, so return it to the supplied version:

```sh
git restore source/soc/memory.toml
```

[Memory map rules](#memory-map-rules) lists what a map must keep.

## Select external RAM

Use `configs/ddr.toml` for the supplied DDR SoC. Its RAM component exports the
blocking memory port, and its memory map inherits the address reservations
from the supplied map. The installed RAM covers `0x80000000` through
`0x9fffffff`. Your system manifest binds the external port to a board controller.
[Build and test a DDR system](fpga.md#use-ddr3-on-the-nexys-video)

```sh
make check configs/ddr.toml
make sim configs/ddr.toml BENCH=system_tb CASE=uart_loader_25
```

Expect the boot-service fixture to accept the UART upload and run its RAM
application against the external storage model.

The Nexys Video controllers transfer 16 bytes per DDR3 burst. Two adjacent
8-byte beats in that burst can share one DDR3 read. An uninterrupted 16-byte
Base data-cache refill from RAM needs one controller read.
MiG can overlap the read of the next burst with a sequential stream. Writes
use one masked controller transfer per beat.
The [board guide](../source/platform/nexys_video/README.md#ddr3-through-mig)
gives the completion edges of each controller and the rules for read reuse.

## Choose the clean-line source

When another cache holds a requested line clean, `atomic_snoop` takes the line from
memory or from that cache. The supplied `CLEAN_LINE_SOURCE = "FROM_MEMORY"` has
the clean holder report its copy while memory supplies the refill.
`FROM_PEER` takes the line from the lowest-numbered clean holder and leaves
memory idle. A MODIFIED holder supplies the line under either policy.
The same table sets two [register stages](#fabric-register-stages).

In `source/memory_fabrics/atomic_snoop/fabric.toml`, change the line under
`[microarchitecture]` to:

```toml
CLEAN_LINE_SOURCE = "FROM_PEER"
```

Run:

```sh
make check configs/duo.toml
make lint configs/duo.toml
make sim configs/duo.toml CASE=directed_array
```

Expect `PASS system_tb case=directed_array` once both tiles fetch and retire through the bus.
The fabric manifest is shared by every SoC that uses `atomic_snoop`, so return it
to the supplied version:

```sh
git restore source/memory_fabrics/atomic_snoop/fabric.toml
```

## Choose the coherence protocol

`probed_data` and `nonblocking_data` accept MSI or MESI and default to MESI. Both
[harts](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts) of `configs/duo.toml` use `probed_data`. Change
`data_cache` in its `[[tiles]]` block to:

```toml
data_cache = { component = "../source/caches/probed_data/component.toml", settings = { COHERENCE_PROTOCOL = "MSI" } }
```

Run:

```sh
make check configs/duo.toml
make lint configs/duo.toml
make sim configs/duo.toml CASE=directed_array
```

Expect `PASS system_tb case=directed_array` once both tiles fetch and retire.
On a one-tile SoC with the direct fabric, such as `configs/base.toml`, run
`BENCH=system_tb CASE=directed` instead.

MSI and MESI caches share the same bus, and the fabric's clean-line source
applies to both. A SoC can give each hart its own `[[tiles]]` block, and
so a different data cache; see
[Change the tile count or fabric](configuration.md#3-change-the-tile-count-or-fabric).

## Add a memory fabric

Build a registered arbiter that captures one request, holds it until downstream completion,
then returns the saved response. Data wins when idle; an accepted fetch keeps ownership until it finishes.
The arbiter serves one tile, so step 3 connects it to `configs/base.toml`, the one-tile SoC.

### 1. Implement the fabric

Create the directories `source/memory_fabrics/lab/rtl`, `source/memory_fabrics/lab/checks`
and `source/memory_fabrics/lab/tb`.
The SoC assembly connects a one-tile fabric's ports by position: clock, reset,
tile interface, memory interface. [Fabric checks](manifests.md#fabric-and-synthesis-checks)
give the order for a fabric with bus master ports and for a tile-array fabric.
Create `source/memory_fabrics/lab/rtl/lab_fabric.sv` with:

```systemverilog
`include "cache_fabric_if.vh"
`include "memory_port_if.vh"

// One selected beat: IDLE captures with data priority, ACTIVE holds the
// downstream command, REPLY publishes its saved completion for one cycle.
// clk/n_rst serve both interfaces; reset can discard an executed response.
module lab_fabric (
    input logic clk,
    input logic n_rst,
    cache_fabric_if.fabric cache_bus,
    memory_port_if.requester ramif
);
    import memory_bus_pkg::*;
    typedef enum logic [1:0] {IDLE, ACTIVE, REPLY} state_t;
    state_t state;
    logic selected_data;
    logic write_beat;
    logic [31:0] address;
    logic [63:0] write_data;
    logic [7:0] mask;
    logic failed;
    logic [63:0] response;
    logic data_active;

    assign data_active = cache_bus.data_read || cache_bus.data_write;
    assign ramif.valid = state == ACTIVE;
    assign ramif.operation = selected_data ?
        (write_beat ? MEMORY_WRITE : MEMORY_READ) : MEMORY_FETCH;
    assign ramif.address = address;
    assign ramif.write_data = write_data;
    assign ramif.byte_enable = mask;
    assign cache_bus.instruction_wait = !(state == REPLY && !selected_data);
    assign cache_bus.data_wait = !(state == REPLY && selected_data);
    assign cache_bus.instruction_error = state == REPLY && !selected_data && failed;
    assign cache_bus.data_error = state == REPLY && selected_data && failed;
    assign cache_bus.instruction_data = response;
    assign cache_bus.data_read_data = response;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            state <= IDLE;
            selected_data <= 0;
            write_beat <= 0;
            address <= 0;
            write_data <= 0;
            mask <= 0;
            failed <= 0;
            response <= 0;
        end
        else begin
            case (state)
                IDLE: begin
                    if (data_active || cache_bus.instruction_read) begin
                        selected_data <= data_active;
                        write_beat <= data_active && cache_bus.data_write;
                        address <= data_active ? cache_bus.data_address : cache_bus.instruction_address;
                        write_data <= cache_bus.data_write_data;
                        mask <= data_active ? cache_bus.data_mask : 8'hff;
                        state <= ACTIVE;
                    end
                end

                ACTIVE: begin
                    if (ramif.complete) begin
                        failed <= ramif.error;
                        response <= ramif.read_data;
                        state <= REPLY;
                    end
                end

                REPLY: begin
                    state <= IDLE;
                end

                default: begin
                    state <= IDLE;
                end
            endcase
        end
    end
endmodule
```

IDLE captures, ACTIVE holds the request, and REPLY completes it once.
The tile holds its fields through REPLY's completion edge.
Reset can discard a response after the target has executed its operation.
The SoC does not use this file until step 3.

### 2. Describe the component

Create `source/memory_fabrics/lab/fabric.toml` with:

```toml
name = "lab_fabric"
dependencies = ["../../contracts/component.toml", "../../soc/contracts.toml"]
verification = "checks/registered.toml"
max_tiles = 1
include_dirs = ["rtl"]
files = ["rtl/lab_fabric.sv"]
test_dirs = ["tb"]
unit_tests = ["lab_fabric_tb"]

[interfaces]
cache = "prism_cache_fabric_v1"
memory = "prism_blocking_memory_v2"

[entrypoints.fabric]
top = "lab_fabric"
files = ["rtl/lab_fabric.sv"]
```

Create `source/memory_fabrics/lab/checks/registered.toml` with:

```toml
stateless_controller = false
```

The check file tells the SoC synthesis audit of the cache request boundary
that this fabric's controller has state (`stateless_controller = false`).
If your fabric reads configurable settings, give each setting an option table
and read it as `PRISM_FABRIC_<KEY>` from the generated `fabric_config.vh`.
See the [settings keys](manifests.md#cache-and-fabric-settings).
The interface keys must match the tile and SoC assembly. `max_tiles = 1` limits this
arbiter to one tile, and without `interfaces.master` it accepts no bus masters.
A fabric for several tiles or bus masters
uses the [array and master keys](manifests.md#fabric-and-synthesis-checks) and
implements the [master beat and clock contract](interfaces.md#bus-master-ports);
the direct fabric's `cache_fabric.sv` is a one-tile example.

### 3. Connect and lint

`configs/base.toml` has one tile. Change its `fabric` line to:

```toml
fabric = "../source/memory_fabrics/lab/fabric.toml"
```

Run:

```sh
make check configs/base.toml
make lint configs/base.toml
```

Expect `PASS check:` with the path of `configs/base.toml`, then lint output with
no `%Warning` or `%Error` lines.

### 4. Test arbitration and completion

Create `source/memory_fabrics/lab/tb/lab_fabric_tb.sv` with:

```systemverilog
`include "cache_fabric_if.vh"
`include "memory_port_if.vh"

// Drives simultaneous fetch and data requests into the fabric with a delayed
// memory target. Checks priority, stable commands, errors and reset recovery.
// Run: make sim source/memory_fabrics/lab/fabric.toml BENCH=lab_fabric_tb
module lab_fabric_tb;
    import memory_bus_pkg::*;
    logic clk = 0;
    logic n_rst = 0;
    cache_fabric_if cache_bus();
    memory_port_if ramif();
    lab_fabric dut(clk, n_rst, cache_bus, ramif);
    always #5 clk = !clk;
    int age;
    int completed;
    logic [31:0] saved_address;
    memory_operation_t saved_operation;
    logic [63:0] saved_data;
    logic [7:0] saved_mask;

    // The target waits two clocks. Address 0x80000018 completes with an error.
    assign ramif.complete = ramif.valid && age == 2;
    assign ramif.error = ramif.complete && saved_address == 32'h80000018;
    assign ramif.read_data = 64'h0123456789abcdef;
    always @(posedge clk) begin
        if (!n_rst) begin
            age <= 0;
            completed = 0;
        end
        else if (ramif.valid) begin
            if (age == 0) begin
                saved_address = ramif.address;
                saved_operation = ramif.operation;
                saved_data = ramif.write_data;
                saved_mask = ramif.byte_enable;
            end
            else begin
                assert ({ramif.address, ramif.operation, ramif.write_data, ramif.byte_enable} ==
                    {saved_address, saved_operation, saved_data, saved_mask})
                else begin
                    $fatal(1, "unstable command");
                end
            end
            if (ramif.complete) begin
                completed = completed + 1;
            end
            age <= age + 1;
        end
        else begin
            age <= 0;
        end
    end

    task automatic tick;
        @(posedge clk);
        #1;
    endtask

    task automatic data_beat(input logic wr, input logic [31:0] addr, input logic expect_error, input logic fetch_too = 0);
        @(negedge clk);
        if (fetch_too) begin
            cache_bus.instruction_read = 1;
        end
        cache_bus.data_read = !wr;
        cache_bus.data_write = wr;
        cache_bus.data_address = addr;
        cache_bus.data_write_data = 64'h1122334455667788;
        cache_bus.data_mask = 8'hf0;
        do begin
            @(posedge clk);
        end while (cache_bus.data_wait);
        assert (cache_bus.data_error == expect_error)
        else begin
            $fatal(1, "data error routing");
        end
        if (!wr && !expect_error) begin
            assert (cache_bus.data_read_data[63:32] == 32'h01234567)
            else begin
                $fatal(1, "read data");
            end
        end
        @(negedge clk);
        cache_bus.data_read = 0;
        cache_bus.data_write = 0;
    endtask

    initial begin
        cache_bus.instruction_read = 0;
        cache_bus.instruction_address = 32'h80000000;
        cache_bus.data_read = 0;
        cache_bus.data_write = 0;
        cache_bus.data_address = 0;
        cache_bus.data_write_data = 0;
        cache_bus.data_mask = 0;
        tick();
        @(negedge clk);
        n_rst = 1;
        // Simultaneous requests: data completes first, fetch remains held.
        data_beat(1, 32'h80000008, 0, 1);
        assert (cache_bus.instruction_wait && completed == 1)
        else begin
            $fatal(1, "data priority");
        end
        assert (saved_operation == MEMORY_WRITE && saved_mask == 8'hf0 &&
            saved_data == 64'h1122334455667788)
        else begin
            $fatal(1, "write payload");
        end
        do begin
            @(posedge clk);
        end while (cache_bus.instruction_wait);
        assert (!cache_bus.instruction_error && completed == 2)
        else begin
            $fatal(1, "fetch completion");
        end
        assert (saved_operation == MEMORY_FETCH && saved_mask == 8'hff && !dut.selected_data)
        else begin
            $fatal(1, "fetch command");
        end
        @(negedge clk);
        cache_bus.instruction_read = 0;
        // Identical adjacent beats are distinct; errors complete and release.
        data_beat(0, 32'h80000010, 0);
        data_beat(0, 32'h80000010, 0);
        data_beat(0, 32'h80000018, 1);
        assert (completed == 5)
        else begin
            $fatal(1, "completion count");
        end
        @(negedge clk);
        cache_bus.instruction_address = 32'h80000018;
        cache_bus.instruction_read = 1;
        do begin
            @(posedge clk);
        end while (cache_bus.instruction_wait);
        assert (cache_bus.instruction_error && cache_bus.data_wait)
        else begin
            $fatal(1, "fetch error routing");
        end
        @(negedge clk);
        cache_bus.instruction_read = 0;
        cache_bus.data_read = 1;
        tick();
        @(negedge clk);
        n_rst = 0;
        cache_bus.data_read = 0;
        #1;
        assert (!ramif.valid && cache_bus.data_wait && cache_bus.instruction_wait)
        else begin
            $fatal(1, "reset gating");
        end
        tick();
        @(negedge clk);
        n_rst = 1;
        data_beat(0, 32'h80000010, 0);
        assert (completed == 1)
        else begin
            $fatal(1, "reset recovery");
        end
        $display("LAB FABRIC PASS");
        $finish;
    end
    initial begin
        #20000;
        $fatal(1, "timeout");
    end
endmodule
```

```sh
make sim source/memory_fabrics/lab/fabric.toml
```

Expect `PASS lab_fabric_tb`, `Summary: 0 skipped, 0 coverage warnings` and a
`PASS sim` line with the fabric manifest's path. The [bench](glossary.md)
supplies delayed responses and errors without a CPU. While `configs/base.toml`
names this fabric, its SoC suite runs the bench too.

Run a program through the fabric in the SoC:

```sh
make sim configs/base.toml BENCH=system_tb CASE=directed
```

Expect `PASS system_tb case=directed` once the tile fetches and retires through `lab_fabric`.
`BENCH=system_tb` selects the SoC bench, because other benches also have a `directed` case.
Before using the fabric on a board, also run [program comparisons](verification.md#compare-one-program)
and follow [the hardware rebuild steps](configuration.md#after-a-hardware-change).

Return `configs/base.toml` to the direct fabric:

```sh
git restore configs/base.toml
```

## Use a memory in your RTL

Store a table in FPGA memory instead of registers by instantiating a [memory primitive](glossary.md).
The RTL states the size and the ports; the platform's FPGA architecture decides how the memory is built.

1. Choose the primitive by when the caller needs the data:

   | Primitive | Read | Write | Use it for |
   | --- | --- | --- | --- |
   | `lut_ram` | In the same cycle as the address, on 1 to 4 ports | One port, whole words | Small tables: register copies, predictor targets, queues, cache tags |
   | `block_ram` | On the next clock edge, with an enable per port | One port, with write lanes | Large storage: cache lines, RAM |
   | `block_rom` | On the next clock edge, with an enable | None | Fixed contents from a file or parameters |

2. Add the primitive to your component's `dependencies`, with a path relative to your manifest:

   ```toml
   dependencies = ["../../memory_primitives/lut_ram/component.toml"]
   ```

3. Instantiate the module. This table holds sixteen 32-bit words with one read port:

   ```systemverilog
   lut_ram #(
       .WIDTH(32),
       .ADDRESS_WIDTH(4)
   ) table_i (
       .clk(clk),
       .write_enable(write_enable),
       .write_address(write_address),
       .write_data(write_data),
       .read_address(read_address),
       .read_data(read_data)
   );
   ```

4. Run `make check` on a system manifest that uses your component.
   Expect `PASS check:`. A platform whose architecture has no file for the primitive
   stops the check with a message that names the primitive and the manifest to edit.

Follow these rules in the RTL that uses a memory:

- Reading a word in the cycle whose clock edge writes it returns the old word. Compare the
  addresses and forward the write data where the caller needs the new word.
- No primitive has a reset. Keep a valid bit per word in resettable registers, or give
  `lut_ram` initial words, before the caller consumes a word that was never written.
- Keep a table in registers when every word is reset, cleared or compared at once,
  because a memory reaches one word per port in each cycle.
- An initialized `lut_ram` starts with `INITIAL_WORDS` only when the FPGA is configured;
  a reset leaves the words last written.

The header of each module, such as
[`lut_ram.sv`](../source/memory_primitives/lut_ram/rtl/lut_ram.sv), is its full contract:
parameters, ports, timing and power-up contents.

## Add an FPGA architecture's memories

Build the memory primitives on a new FPGA architecture without editing the RTL that uses them.
An [architecture manifest](glossary.md) gives one source file per primitive, and each platform names its
architecture. Before a build, Prism replaces each primitive's portable file with the architecture's file.
Simulation and lint always compile the portable files.

1. Create the directory `source/memory_primitives/architectures/myfpga/rtl`.

2. Create `source/memory_primitives/architectures/myfpga/architecture.toml` with:

   ```toml
   name = "myfpga"
   dependencies = ["../../lut_ram/component.toml", "../../block_ram/component.toml", "../../block_rom/component.toml"]

   [memory_primitives] # Module name on the left; its source file, or "portable".
   lut_ram = "rtl/lut_ram.sv"
   block_ram = "portable"
   block_rom = "portable"

   [[test_runners]] # The primitives' benches with the files above.
   script = "../../../../verification/memory_architecture.py"
   requires = ["verilator"]
   ```

   Write `"portable"` where synthesis already builds the right memory from the portable file.

3. Create `source/memory_primitives/architectures/myfpga/rtl/lut_ram.sv` with:

   ```systemverilog
   // lut_ram for the myfpga architecture.
   module lut_ram #(
       parameter int WIDTH = 32,
       parameter int ADDRESS_WIDTH = 5,
       parameter int READ_PORTS = 1, // 1..4; use a second lut_ram for further readers
       parameter int INITIAL_COUNT = 0,
       parameter logic [(INITIAL_COUNT > 0 ? INITIAL_COUNT : 1)-1:0][WIDTH-1:0] INITIAL_WORDS = '0
   ) (
       input logic clk,
       input logic write_enable,
       input logic [ADDRESS_WIDTH-1:0] write_address,
       input logic [WIDTH-1:0] write_data,
       input logic [READ_PORTS-1:0][ADDRESS_WIDTH-1:0] read_address,
       output logic [READ_PORTS-1:0][WIDTH-1:0] read_data
   );
       localparam int WORDS = 1 << ADDRESS_WIDTH;

       if (WIDTH < 1 || ADDRESS_WIDTH < 1 || READ_PORTS < 1 || READ_PORTS > 4 ||
               INITIAL_COUNT < 0 || INITIAL_COUNT > WORDS) begin : invalid_geometry
           $error("lut_ram: WIDTH=%0d ADDRESS_WIDTH=%0d READ_PORTS=%0d INITIAL_COUNT=%0d is out of range",
               WIDTH, ADDRESS_WIDTH, READ_PORTS, INITIAL_COUNT);
       end

       (* ram_style = "distributed" *) logic [WIDTH-1:0] storage [WORDS];

       if (INITIAL_COUNT > 0) begin : initialize
           initial begin
               for (int index = 0; index < INITIAL_COUNT; index++) begin
                   storage[index] = INITIAL_WORDS[index];
               end
           end
       end

       always_ff @(posedge clk) begin
           if (write_enable) begin
               storage[write_address] <= write_data;
           end
       end

       for (genvar port = 0; port < READ_PORTS; port++) begin : read_port
           assign read_data[port] = storage[read_address[port]];
       end
   endmodule
   ```

   Replace the `ram_style` attribute with the one that selects small memories in your synthesis tool.
   Every file you list keeps the module name, parameters and ports of the primitive's portable file.
   Where an attribute is not enough, the file can instantiate the vendor's memory, as
   [`agilex3/rtl/lut_ram.sv`](../source/memory_primitives/architectures/agilex3/rtl/lut_ram.sv) does.

4. Name the architecture in your [platform manifest](fpga.md#5-port-to-another-board):

   ```toml
   architecture = "../../memory_primitives/architectures/myfpga/architecture.toml"
   ```

5. Run the primitives' benches with your files:

   ```sh
   make sim source/memory_primitives/architectures/myfpga/architecture.toml
   ```

   Expect `PASS lut_ram_tb` and a `PASS` line for each other file you listed.
   Add the runner argument `--questa-source` with a file inside the Questa installation when your files
   instantiate modules that Altera's simulation library defines, as
   [`agilex3/architecture.toml`](../source/memory_primitives/architectures/agilex3/architecture.toml) does.

6. Run `make synth` on a system manifest for the board, then read the memory section of the
   synthesis report. Expect each instance in the kind of memory you chose. If a
   table is reported as registers, instantiate the vendor's memory in its file, as in step 3.

## Memory map rules

ROM and RAM `*_bytes` give installed storage; `*_reserved_bytes` give their decoded
address windows. The supplied map installs 4 KiB ROM and 64 KiB RAM. Each size
is a positive multiple of eight; [change RAM or ROM size](configuration.md#4-change-ram-or-rom-size)
resizes them. LR.W, SC.W and the AMOs succeed only in installed RAM; elsewhere they
never access memory or a device. [Base and Singlecycle](cores.md#how-base-executes-atomics)
and [Hazard3](hazard3.md#native-cpu-reference) give the access faults they raise.
Keep all storage windows and the MMIO aperture disjoint. Keep
[peripheral regions](glossary.md) aligned, disjoint and inside the aperture.
The supplied [SoC assembly](glossary.md) requires 4 KiB regions named `sysctrl`,
`timer`, `irq`, `gpio_a`, `uart`, `spi` and `i2c`; the
[component's MMIO requirements](manifests.md#memory-map) give the region names
and geometry. A region reserves addresses; installing a device in it is a
separate SoC edit. The [application SDK](firmware.md#5-refresh-the-sdk)
exports bindings, interrupt macros and handler names only for devices installed in your SoC.

The map also holds interrupt source numbers (`[interrupts]`), DMA request numbers
(`[dma_requests]`) and watchdog exemption bits (`[exempt]`). Choose names that
give each [generated macro](peripherals.md#c-names) a distinct spelling. For
example, region `dma_request_input` and DMA request `input_base` both produce
`PRISM_DMA_REQUEST_INPUT_BASE`. The [memory map keys](manifests.md#memory-map)
describe every key.

## Fabric register stages

The `[microarchitecture]` table of `source/memory_fabrics/atomic_snoop/fabric.toml`
also sets two register stages. Arbitration always registers the winner's
transaction kind and address, so peer lookups and completions come from bus
registers. Each enabled stage adds one clock per beat, and both settings keep
line transactions atomic.

| Key | Default | When `true` |
| --- | --- | --- |
| `REGISTERED_REQUEST` | `false` | Captures each selected beat, including peer data, before memory |
| `REGISTERED_RESPONSE` | `true` | Captures each completion and returned beat; adds one clock to an ownership upgrade |

## Watchdog reset exemptions

The memory map's `[exempt]` table assigns a bit and a block address to each eligible
device. `region` names its peripheral region; optional `offset` defaults to zero and
matches the installed register bank's offset. Give each eligible peripheral instance
and machine timer its own entry when installing a watchdog. A second UART or GPIO
bank gets its own address and bit, including when it shares a region.
Follow the interrupt source bit numbers where a block has an interrupt identity;
the supplied map assigns the machine timer bit 9 and leaves bit 6, the watchdog's
own interrupt, unused. Leave [always-reset blocks](watchdog.md#what-a-watchdog-reset-keeps), such as
the watchdog and DMA, out of `[exempt]`.

Do not name a block `word`, `mask` or `words`; SDK helper macros use those names.
Bits are unique nonnegative integers. Duplicate block addresses and assignments to
always-reset blocks fail validation. The highest bit sets the number of 32-bit
EXEMPT words, with at least one word. Firmware uses `PRISM_WATCHDOG_EXEMPT_<BLOCK>`,
`PRISM_WATCHDOG_EXEMPT_WORD(bit)` and `PRISM_WATCHDOG_EXEMPT_MASK(bit)` from its SDK.
Uninstalled blocks read as zero in EXEMPT and ignore writes. Rebuild the SDK and hardware
after editing this table, following the [rebuild table](configuration.md#after-a-hardware-change).

## RAM and ROM

RAM has byte writes and keeps its storage across reset; its protocol state resets.
ROM is read-only during execution and holds the [boot service](glossary.md) or a parking instruction.
Accesses outside installed storage, writes to ROM, and instruction fetches from MMIO return bus errors.
The map supplies both storage depths and the software memory bounds;
[change RAM or ROM size](configuration.md#4-change-ram-or-rom-size) to resize them.
The on-chip RAM debug port reads the full installed RAM and accepts word writes during
reset for [gate-level program loading](verification.md#8-compare-a-netlist-with-rtl).

The [bus contract](interfaces.md#system-bus-and-targets) gives on-chip RAM, ROM, system bus
and MMIO latencies counted from presentation, command stability through completion
and the [RAM debug port](interfaces.md#physical-ram-debug-port) timing.

## Caches and visibility

Your tile manifest chooses instruction and data caches independently of the core.
The supplied instruction cache holds 128 bytes in direct-mapped eight-byte lines.
The supplied data caches hold 256 bytes in two-way sets of sixteen-byte lines.
[Change caches](configuration.md#change-caches) sets their sets, ways, line size
and store-queue depth or removes either cache. All supplied allocating caches
accept 1, 2, 4 or 8 ways and 8, 16, 32 or 64 bytes
per line. Allocating data caches on one coherent fabric use the same line size.
Each cache manifest lists its accepted settings under
[`microarchitecture_options`](manifests.md#cache-and-fabric-settings).
Storage origins and sizes hold whole cache lines; see
[change RAM or ROM size](configuration.md#4-change-ram-or-rom-size).
In the data caches, only the cacheable RAM window allocates lines; ROM and MMIO
accesses bypass them and keep their byte enables. Reset and invalidation clear line validity.

A retired store can wait in a [store queue](#store-queue) or a
[miss slot](#nonblocking-data-cache), or leave a dirty line in a cache.
Cleaning or evicting the line makes it visible to backing RAM.
FENCE requests a data clean on every supplied core. On Base, [FENCE can retire during the clean](cores.md#non-blocking-fence).
To signal a handoff, put the store that publishes the flag or starts the device after FENCE.
That store waits for the clean. A RAM debug read sees physical storage and can still see
old data at FENCE retirement. FENCE.I also invalidates instructions before refetch.

The `probed_data` and `nonblocking_data` caches use MSI or MESI coherence.
[Choose the coherence protocol](#choose-the-coherence-protocol) sets it per cache.
Under MESI, a load miss installs EXCLUSIVE when every peer misses, or SHARED when a peer holds the line.
Under MSI, every successful load refill installs SHARED.
Before a store merges into a line, the cache acquires sole ownership. A missing
line refills through `COHERENT_READ_EXCLUSIVE` and installs MODIFIED. A merge into
EXCLUSIVE or MODIFIED proceeds locally; a SHARED line first invalidates peers
with `COHERENT_UPGRADE`. A cache can accept the store before it acquires ownership.
A completed write-back leaves the line EXCLUSIVE under MESI or SHARED under MSI.
A read snoop downgrades a resident line to SHARED, and an ownership snoop invalidates it.
The [coherent bus contract](interfaces.md#coherent-bus) defines these transfers.

Your SoC's two tiles share one RAM, ROM and peripheral set through `atomic_snoop`.
A dirty peer supplies a requested line while the bus updates memory with the same
beats, so another cache can observe a stored value before the storing hart cleans
its cache. Cacheless tiles share data the same way through
[nonallocating beats](interfaces.md#nonallocating-beats). For shared code, clean the
writer's dirty data before the executing hart runs FENCE.I. Instruction caches are
not snooped; each hart that executes modified code must run FENCE.I before fetching it.

### Nonblocking data cache

Select `nonblocking_data` in the [tile manifest](configuration.md#change-caches)
to let a hit complete while a store fetches its line. The tile adapter posts
ordinary stores to installed RAM. The hart can continue once the cache accepts
the store. The store reaches other harts when the cache owns the line and
merges the bytes. Device accesses, line locks and maintenance wait for pending
stores. A failed posted refill reports the lost line through [MWBERR](#memory-errors).

Two request slots share one line transfer. During a refill, an independent load
or a store to a line the cache owns can hit another way in the same set or a
line in another set.
A request for the victim waits. A second miss occupies the other slot until the
first finishes. Requests for the same missing line share the refill and see
stores in request order. A failed refill faults each waiting request that needs
a response and reports a lost posted store once.

A dirty victim waits in one of `WRITE_BUFFERS` write buffers, set in the cache's
[component manifest](manifests.md#cache-and-fabric-settings) (1 to 8, default 2),
and returns to memory when no miss needs the fabric. A clean victim also takes a
buffer, as an eviction notice that leaves without a transfer, so size
`WRITE_BUFFERS` for both kinds of victim. Requests wait while a line installs
with one buffer free. A request that waited there can wait one more cycle when
the victim takes that buffer. A load that first reaches the cache in the
cycle its own line installs gets its data three cycles later, while other
requests proceed. A store in that cycle, and any request that arrives a cycle
later, hits at once.

A hart that raises `defer_ready` on the
[tile interface](interfaces.md#core-and-cache-channels) gets each miss back as a
completion and can send its next access meanwhile, so a hit can finish while an
older load waits. The Minor core does this. A hart that keeps `defer_ready` low
holds a demand load on the port through its completion.

### Replacement order

[Choose a replacement policy](configuration.md#choose-a-replacement-policy) for
each cache. The cache captures a victim when a miss starts and keeps it through
write-back and refill. Only a successful final beat installs a line. A queued
store updates the order when it reaches the cache. A snoop can free a way
without changing the relative order of the surviving lines.

At a tree node with `n` children, one bit per pair records which child was used
more recently. The node needs `n × (n − 1) / 2` bits per set. A hit or insertion
updates the nodes on the path to its way. For eight ways, the choices are

| `PLRU_LEVELS` | Fanout from root to leaves | Bits per set |
| --- | --- | --- |
| `[2, 4, 8]` | 2, 2, 2 | 7 |
| `[2, 8]` | 2, 4 | 13 |
| `[4, 8]` | 4, 2 | 10 |
| `[8]` | 8 | 28 |

One level gives exact LRU. FIFO uses the same single level and records only
insertions. Random uses one 16-bit shift register per cache. These counts
exclude tags, data and validity.

The [shared module](../source/caches/replacement/rtl/cache_replacement.sv)
gives invalid ways priority. The coherent data cache looks up the hart and
queue sets in parallel. Only the selected operation updates the policy state.

### Bus masters and cache coherence

A bus-master peripheral such as [DMA](dma.md) supplies memory accesses independently
of a tile. Both supplied fabrics accept bus masters: `atomic_snoop` in your SoC and
the direct fabric of `configs/base.toml`. Each fabric keeps master beats coherent
with the private data caches as [nonallocating beats](interfaces.md#nonallocating-beats)
describes. Before a master reads RAM, the fabric writes a cache's modified copy of
the line to memory; a master write invalidates every cached copy after that
write-back, so a byte write preserves the other bytes of a dirty line. Software
issues no cache maintenance for DMA buffers. On the direct fabric, the tile's data
cache answers these snoops through its [coherent bus](interfaces.md#coherent-bus)
port, so DMA there needs `probed_data`, `nonblocking_data` or the uncached transport.
A DMA unit's read and write are separate transactions, so keep buffers owned by
one producer or consumer until the transfer finishes.

Apply these rules when handing buffers to DMA:

1. With a coherent data cache, a hart can store a buffer and start DMA
   without a FENCE between them. Its DMA register write is uncached, so it waits
   until pending stores reach the cache. The fabric then observes dirty lines
   through snoops. Wait for DMA completion before reading
   or reusing its destination.
2. Another hart's queued stores stay private until they drain into its cache.
   Have that hart publish a flag after FENCE. The flag store waits for its
   [store queue](#store-queue) to drain and its dirty lines to reach RAM.
3. DMA completion covers data visibility. Before executing code written by DMA,
   run FENCE.I on the executing hart, following the [instruction-cache rule](#caches-and-visibility).

For fallible memory targets, also handle [dirty-line write failures](#memory-errors).

### Store queue

The `probed_data` data cache holds completed stores in a store queue of
`STORE_QUEUE_SIZE` entries; [cache configuration](configuration.md#change-caches) sets the depth,
and zero removes the queue.
A store that misses completes into the queue instead of waiting for its refill.
Every queued store has completed, so a trap never discards one.
Queued stores stay private to their hart: snoops inspect only resident lines.
The cache drains the queue in order while it serves no access, and a queued store
becomes visible to peers when its drain merges it into a line the cache owns.
A load can therefore forward its own queued value while a peer holds a later
visible store to the same word. Accesses that meet queued stores behave as follows:

| Access | Queued stores | Result |
| --- | --- | --- |
| Store to an owned resident line | Queue has room; none overlap it | Writes the cache ahead of them |
| Store to a SHARED line | Queue has room | Joins the queue for ownership acquisition |
| Store to a resident line | Queue has room; some overlap it | Joins the queue behind them |
| Store to a missing line | Queue has room | Joins the queue |
| Any cacheable store | Queue full | Waits for the oldest store to leave |
| Load | The youngest overlapping one covers it | Returns that store's data |
| Load | The youngest overlapping one covers part of it | Waits until no queued store overlaps it |
| Load | None overlap it | Reads the cache or refills |
| Uncached access | Any | Waits until the queue is empty |

The clean requested by FENCE, FENCE.I or a terminal flush moves every queued store
into the cache before writing back dirty lines. The cache acknowledges the clean
after the write-backs finish.
A store whose line lies outside installed RAM never joins the queue; it raises a
precise store access fault.

## Memory errors

A failed fetch or load raises its precise access fault, and so does a store that fails before it retires. The fault address reaches `mtval`.
A failed write-back concerns a store that can have retired already: Base, Minor, SERV and Singlecycle with a D-cache drop the line,
continue the miss or cleanup, record the lost line in MWBERR and raise machine interrupt 16.
A store in a store queue has also completed, so a failed refill for it drops the store and is reported the same way.
Minor retires every store to installed RAM before the cache sees its write. With an uncached transport or a cache
without a store queue, it reports a failed write or store refill in installed RAM the same way, where Base raises a precise store access fault.
Some beats can have reached memory before failure; restore or report the affected line.
A failed dirty-line write ahead of a master beat reports the loss to the supplying
hart in the same way. The master's beat then completes with error without reaching
memory, so a [DMA](dma.md#registers) channel stops with READ_ERROR or WRITE_ERROR.

| MWBERR bits | Field | Meaning |
| --- | --- | --- |
| 31:2 | LINE | First lost line's aligned address |
| 1 | OVERFLOW | Another line lost while VALID was set |
| 0 | VALID | Recorded loss; drives pending interrupt 16 |

MWBERR is CSR `0x7c0`. Writing zero clears VALID/OVERFLOW; writing one preserves them.
Read and clear MWBERR with one instruction:

```c
#include "riscv.h"

uint32_t take_writeback_error(void)
{
    return csr_read_clear(PRISM_CSR_MWBERR, MWBERR_VALID | MWBERR_OVERFLOW);
}
```

Enable `mie` bit 16 and global MIE to receive the interrupt. The boot service's trap handler records the MWBERR value in `last_fault.mtval` and resumes.
Uncached Singlecycle and SERV tiles have the CSR but no write-backs. Hazard3 treats this CSR access
as illegal and loses a rejected write-back without an interrupt; see the
[Hazard3 reference](hazard3.md#native-cpu-reference) before using a fallible memory target.
