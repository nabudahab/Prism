# Add a peripheral

Add a small PWM peripheral to your [SoC](glossary.md), handle its interrupt in C and route its output to a Nexys Video pin.

## Before you start

- [Check your SoC and system manifests](nexys_video_quickstart.md#1-check-your-soc-and-system-manifests)
- [Build and program the FPGA](nexys_video_quickstart.md#2-build-and-program-the-fpga)
- [Build and upload blink](nexys_video_quickstart.md#3-build-and-upload-blink)
- [Register conventions, names and interrupts](peripherals.md#register-conventions-names-and-interrupts)
- [Add a device](configuration.md#add-a-device)
- [Memory map rules](memory.md#memory-map-rules)
- [MMIO interface](interfaces.md#mmio-and-clock-crossing)

## 1. Implement the device

This teaching device has one counter and one output; the supplied [PWM peripheral](peripherals.md#pwm) has four timers.
Create `source/soc/peripherals/pwm_lab/rtl` and `source/soc/peripherals/pwm_lab/tb`.
Create `source/soc/peripherals/pwm_lab/rtl/pwm_lab.sv` with:

<!-- pilot-file: source/soc/peripherals/pwm_lab/rtl/pwm_lab.sv -->
```systemverilog
`include "mmio_if.vh"

// PWM in bus.clk's domain; asynchronous active-low bus.n_rst clears all state.
// The registered pwm_lab_out follows the timer phase and control one clock
// later to prevent comparator glitches on the pad.
//
// Offset  Name         Access  Fields and side effects
// 0x00    PERIOD       RW      [31:0] clocks per cycle; zero holds output low.
//                              A write restarts the counter.
// 0x04    DUTY         RW      [31:0] high clocks; DUTY >= PERIOD gives full high.
//                              A write restarts the counter.
// 0x08    CTRL         RW      [0] ENABLE starts counting/output; a low-byte
//                              write changes ENABLE. Any write restarts count.
// 0x0C    IRQ_ENABLE   RW      [0] WRAP enables the retained wrap event at irq.
// 0x10    IRQ_PENDING  RO/W1C  [0] WRAP latches a wrap; writing one clears it.
//                              A simultaneous wrap sets it again.
//
// Offsets are relative to the 32-byte-aligned BASE_ADDRESS.
// A valid beat completes at the next rising bus.clk edge (ready always high).
// The host holds request fields through that edge and selects one 32-bit half
// of an aligned 64-bit beat. PERIOD/DUTY merge enabled bytes; bit registers
// change only when their low byte is enabled. Partial writes also restart the
// counter. Reads have no side effects.
// Bad offsets, unaligned beats and empty/two-half masks error without effects.
// irq is the retained pending level masked by IRQ_ENABLE. Software clears the
// device before the controller completes its claim. Multiple wraps coalesce.
module pwm_lab #(
    parameter logic [31:0] BASE_ADDRESS = 32'h40050000
) (
    mmio_if.device bus, // bus.clk and asynchronous active-low bus.n_rst
    output logic pwm_lab_out,
    output logic irq
);
    logic [31:0] period;
    logic [31:0] duty;
    logic [31:0] count;
    logic enabled;
    logic irq_enable;
    logic pending;

    logic [31:0] write_data;
    logic [31:0] read_data;
    logic [31:0] write_mask; // enabled bytes expanded into bit masks
    logic upper; // upper 32-bit word of the beat
    logic valid_lanes; // nonempty mask within one word
    logic selected; // aligned address within this bank
    logic write_ok; // accepted error-free write
    logic restart; // write restarts the waveform counter
    logic wrap_event; // enabled counter reaches the cycle end
    logic acknowledge; // IRQ_PENDING.WRAP write-one-to-clear
    logic [2:0] index; // register number, offset / 4
    logic [3:0] lanes; // byte enables within the selected word

    assign upper = |bus.byte_enable[7:4];
    assign lanes = upper ? bus.byte_enable[7:4] : bus.byte_enable[3:0];
    assign valid_lanes = |lanes && !(upper && |bus.byte_enable[3:0]);
    assign index = {bus.address[4:3], upper};
    assign selected = bus.address[31:5] == BASE_ADDRESS[31:5] &&
                      bus.address[2:0] == 0 && index <= 4;
    assign write_data = upper ? bus.write_data[63:32] : bus.write_data[31:0];

    assign bus.ready = 1'b1;
    assign bus.error = !selected || !valid_lanes;
    assign write_ok = bus.valid && bus.write && !bus.error;
    assign restart = write_ok && index <= 2;
    assign wrap_event = enabled && period != 0 && !restart && count >= period - 32'd1;
    assign acknowledge = write_ok && index == 4 && lanes[0] && write_data[0];

    assign irq = bus.n_rst && pending && irq_enable;

    // Read multiplexer and byte-lane mask for merging writes.
    always_comb begin
        for (int b = 0; b < 4; b++) begin
            write_mask[8*b +: 8] = {8{lanes[b]}};
        end
        case (index)
            0: begin
                read_data = period;
            end

            1: begin
                read_data = duty;
            end

            2: begin
                read_data = {31'b0, enabled};
            end

            3: begin
                read_data = {31'b0, irq_enable};
            end

            4: begin
                read_data = {31'b0, pending};
            end

            default: begin
                read_data = 0;
            end
        endcase
    end

    assign bus.read_data = upper ? {read_data, 32'b0} : {32'b0, read_data};

    // A wrap on the same edge as its W1C keeps IRQ_PENDING.WRAP set.
    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            period <= 0;
            duty <= 0;
            count <= 0;
            pwm_lab_out <= 0;
            enabled <= 0;
            irq_enable <= 0;
            pending <= 0;
        end
        else begin
            pwm_lab_out <= enabled && period != 0 && count < duty;
            if (!enabled || period == 0 || restart || wrap_event) begin
                count <= 0;
            end
            else begin
                count <= count + 32'd1;
            end
            pending <= (pending && !acknowledge) || wrap_event;
            if (write_ok) begin
                case (index)
                    0: begin
                        period <= (period & ~write_mask) | (write_data & write_mask);
                    end

                    1: begin
                        duty <= (duty & ~write_mask) | (write_data & write_mask);
                    end

                    2: begin
                        if (lanes[0]) begin
                            enabled <= write_data[0];
                        end
                    end

                    3: begin
                        if (lanes[0]) begin
                            irq_enable <= write_data[0];
                        end
                    end

                    default: begin
                    end
                endcase
            end
        end
    end

    initial begin
        if (BASE_ADDRESS[4:0] != 0) begin
            $fatal(1, "PWM base requires 32-byte alignment");
        end
    end
endmodule
```

PERIOD sets the cycle length, DUTY the high clocks, and CTRL.ENABLE starts the timer.
The registered output follows one peripheral clock after phase and register changes.
Reset clears the output asynchronously.
A wrap event stays pending while masked, and a wrap on the same clock as its
[W1C](peripherals.md#register-access) keeps it pending.

## 2. Describe registers and ports

Create `source/soc/peripherals/pwm_lab/component.toml` with:

<!-- pilot-file: source/soc/peripherals/pwm_lab/component.toml -->
```toml
name = "pwm_lab"
dependencies = ["../../contracts.toml"]
include_dirs = ["rtl"]
files = ["rtl/pwm_lab.sv"]
test_dirs = ["tb"]
unit_tests = ["pwm_lab_tb"]
register_bytes = 20
address_alignment = 32
base_parameter = "BASE_ADDRESS"

[interfaces]
mmio = "prism_mmio64_v1"
software = "prism_pwm_lab_registers_v1"

[entrypoints.peripheral]
top = "pwm_lab"
files = ["rtl/pwm_lab.sv"]

[ports.pwm_lab_out]
direction = "output"
width = 1

[interrupt]
interface = "prism_level_irq_v1"
port = "irq"
kind = "external"

[[registers]]
name = "period"
offset = 0
access = "rw"

[[registers]]
name = "duty"
offset = 4
access = "rw"

[[registers]]
name = "ctrl"
offset = 8
access = "rw"
fields = { enable = { lsb = 0, width = 1 } }

[[registers]]
name = "irq_enable"
offset = 12
access = "rw"
fields = { wrap = { lsb = 0, width = 1 } }

[[registers]]
name = "irq_pending"
offset = 16
access = "rw"
fields = { wrap = { lsb = 0, width = 1 } }
```

`register_bytes` covers 20 bytes; `address_alignment` requires a 32-byte-aligned base.
The [MMIO bus](interfaces.md#mmio-and-clock-crossing) forwards each beat's full
address without subtracting the base, so `pwm_lab.sv` compares bits 31:5 with
`BASE_ADDRESS` and takes the register index from bits 4:3 and the byte enables.
`base_parameter` passes the installed base address into `BASE_ADDRESS`, so a SoC
build replaces the RTL's default `0x40050000` with the region base that step 3
reserves, `0x400a0000`. The default serves the standalone bench in step 5.
A device without `base_parameter` that decodes only low address bits sets its
`address_alignment` to the power of two that those bits span, so every installed
base leaves them zero; UART decodes bits 4:0 and sets 32.
The [register description](glossary.md) supplies C types and fields; keep it equal
to the RTL. Its `name`, `pwm_lab`, names the C type `prism_pwm_lab_regs_t` and the
field macros, such as `PRISM_PWM_LAB_CTRL_ENABLE_MASK`. Paths are component-relative.

## 3. Reserve a region and interrupt source

The supplied memory map, `source/soc/memory.toml`, has no region or interrupt
source for this device. In it, add `pwm_lab = 10` under `[interrupts]`:

```toml
pwm_lab = 10
```

Under `[mmio.regions]`, add:

```toml
pwm_lab = { base = 0x400a0000, bytes = 0x1000, registers = "peripherals/pwm_lab/component.toml" }
```

Source 10 and address `0x400a0000` are unused in the supplied map. If your SoC
manifest also installs a [watchdog](watchdog.md), add this line under `[exempt]`,
so a watchdog reset can preserve the device:

```toml
pwm_lab = { bit = 6, region = "pwm_lab" }
```

Without it, `make check` on a SoC with a watchdog stops in step 4, names the
missing exempt assignment and prints the line above for you to add.

```sh
make check configs/duo.toml
```

Expect `PASS check: …/configs/duo.toml`. The region reserves 4 KiB of addresses;
the device decodes 20 bytes of it once you install it.

## 4. Expose the output

Append to `configs/duo.toml`:

```toml
[peripherals.pwm_lab] # Teaching PWM: one counter and one output.
component = "../source/soc/peripherals/pwm_lab/component.toml"
connections = { pwm_lab_out = "pwm_lab_out" }
```

The device name `pwm_lab` selects the region and interrupt source of the same name.
The component's `[ports.pwm_lab_out]` and this `connections` line create the
one-bit SoC output `pwm_lab_out`, which your system manifest can route to a board
pin as `mcu.pwm_lab_out`. Run:

```sh
make check configs/duo.toml
make lint configs/duo.toml
```

Expect `PASS check: …/configs/duo.toml`, then a `Generated inputs:` line naming a
directory whose `soc_ports.vh` declares `output wire pwm_lab_out`. Lint then
finishes without errors.

## 5. Test registers, waveform and interrupts

Create `source/soc/peripherals/pwm_lab/tb/pwm_lab_tb.sv` with:

```systemverilog
`timescale 1ns/1ps
`include "mmio_if.vh"

// Drives pwm_lab at its default base 0x40050000 directly through mmio_if.
// The host drives requests on falling edges and samples ready, error and
// read data before the rising completion edge.
// Checks reset values, byte-lane merges, error responses, a PERIOD 4/DUTY 2
// waveform, masked and retained wrap events, W1C, zero and full duty, zero
// period and asynchronous reset.
// The wrap/W1C trial aligns a transaction with the fourth enabled clock.
// Run: make sim source/soc/peripherals/pwm_lab/component.toml BENCH=pwm_lab_tb
module pwm_lab_tb;
    logic clk = 0; // MMIO clock
    logic n_rst = 0; // asynchronous active-low reset
    always #5 clk = !clk;
    mmio_if bus();
    wire pwm_lab_out;
    wire irq;
    assign bus.clk = clk;
    assign bus.n_rst = n_rst;
    pwm_lab dut(.bus(bus), .pwm_lab_out(pwm_lab_out), .irq(irq));

    task automatic beat(input bit wr, input logic [31:0] address,
                        input logic [7:0] mask, input logic [63:0] data,
                        input bit error_expected, input logic [63:0] read_expected);
        @(negedge clk);
        bus.valid = 1;
        bus.write = wr;
        bus.address = address;
        bus.byte_enable = mask;
        bus.write_data = data;
        #1;
        assert(bus.ready && bus.error == error_expected) else begin
            $fatal(1, "response");
        end
        if (!wr && !error_expected) begin
            assert(bus.read_data == read_expected) else begin
                $fatal(1, "read %h != %h", bus.read_data, read_expected);
            end
        end
        @(posedge clk);
        #1;
        @(negedge clk);
        bus.valid = 0;
    endtask
    task automatic put(input int offset, input logic [31:0] value);
        beat(1, 32'h40050000 + (32'(offset) & 32'hfffffff8),
             offset[2] ? 8'hf0 : 8'h0f,
             offset[2] ? {value, 32'b0} : {32'b0, value}, 0, 0);
    endtask
    task automatic get(input int offset, input logic [31:0] value);
        beat(0, 32'h40050000 + (32'(offset) & 32'hfffffff8),
             offset[2] ? 8'hf0 : 8'h0f, 0, 0,
             offset[2] ? {value, 32'b0} : {32'b0, value});
    endtask
    initial begin
        bus.valid = 0;
        bus.write = 0;
        bus.address = 0;
        bus.byte_enable = 0;
        bus.write_data = 0;
        #1;
        assert(!pwm_lab_out && !irq) else begin
            $fatal(1, "reset outputs");
        end
        repeat (2) @(negedge clk);
        n_rst = 1;
        for (int offset = 0; offset <= 16; offset += 4) begin
            get(offset, 0);
        end
        for (int lane = 0; lane < 8; lane++) begin
            beat(1, 32'h40050000, 8'(1 << lane), 64'h8877665544332211, 0, 0);
        end
        get(0, 32'h44332211);
        get(4, 32'h88776655);
        beat(1, 32'h40050000, 8'h00, '1, 1, 0);
        beat(1, 32'h40050000, 8'h11, '1, 1, 0);
        beat(1, 32'h40050001, 8'h0f, '1, 1, 0);
        beat(1, 32'h40050010, 8'hf0, '1, 1, 0);
        beat(0, 32'h40050020, 8'h0f, 0, 1, 0);
        get(0, 32'h44332211);
        get(4, 32'h88776655);
        put(0, 4);
        put(4, 2);
        beat(1, 32'h40050008, 8'h02, '1, 0, 0);
        get(8, 0);
        put(8, 1);
        assert(!pwm_lab_out) else begin
            $fatal(1, "Output must stay low on timer start edge");
        end
        @(posedge clk);
        #1;
        for (int tick = 0; tick < 4; tick++) begin
            assert(pwm_lab_out == (tick < 2)) else begin
                $fatal(1, "PWM tick %0d", tick);
            end
            @(posedge clk);
            #1;
        end
        assert(!irq) else begin
            $fatal(1, "masked event");
        end
        get(16, 1);
        put(12, 1);
        assert(irq) else begin
            $fatal(1, "retained event unmask");
        end
        put(8, 0);
        put(16, 0);
        get(16, 1);
        beat(1, 32'h40050010, 8'h02, '1, 0, 0);
        get(16, 1);
        put(16, 1);
        get(16, 0);
        assert(!irq && !pwm_lab_out) else begin
            $fatal(1, "clear/disable");
        end
        put(8, 1);
        repeat (3) @(posedge clk);
        @(negedge clk);
        bus.valid = 1;
        bus.write = 1;
        bus.address = 32'h40050010;
        bus.byte_enable = 8'h0f;
        bus.write_data = 1;
        @(posedge clk);
        #1;
        assert(irq) else begin
            $fatal(1, "wrap must win W1C");
        end
        @(negedge clk);
        bus.valid = 0;
        put(8, 0);
        put(16, 1);
        put(4, 0);
        put(8, 1);
        repeat (5) begin
            @(posedge clk);
            #1;
            assert(!pwm_lab_out) else begin
                $fatal(1, "zero duty");
            end
        end
        put(4, 5);
        repeat (5) begin
            @(posedge clk);
            #1;
            assert(pwm_lab_out) else begin
                $fatal(1, "full duty");
            end
        end
        put(0, 0);
        repeat (5) begin
            @(posedge clk);
            #1;
            assert(!pwm_lab_out) else begin
                $fatal(1, "zero period");
            end
        end
        @(negedge clk);
        n_rst = 0;
        #1;
        assert(!irq && !pwm_lab_out) else begin
            $fatal(1, "active reset");
        end
        @(negedge clk);
        n_rst = 1;
        for (int offset = 0; offset <= 16; offset += 4) begin
            get(offset, 0);
        end
        $display("PASS: PWM registers, byte lanes, errors, waveform and IRQ/W1C");
        $finish;
    end
    initial begin
        #20000;
        $fatal(1, "PWM timeout");
    end
endmodule
```

Run:

```sh
make sim source/soc/peripherals/pwm_lab/component.toml
```

Expect `PASS pwm_lab_tb` and a final `PASS sim` line. The SoC suite also runs this bench when your SoC manifest installs the device.

## 6. Run the C application

Refresh the [blink application](nexys_video_quickstart.md#3-build-and-upload-blink) so its SDK includes the device:

```sh
make sdk configs/system.toml OUTPUT_DIR=local/blink
```

Expect `SDK: …/local/blink (base, rv32imac_zicsr_zifencei)`. The refreshed
`sdk/target/prism_memory_map.h` names the device from its device name:

| Name | Value | Meaning |
| --- | --- | --- |
| `PRISM_PWM_LAB_BASE` | `0x400a0000` | Base address; `PRISM_PWM_LAB` points to the registers there |
| `PRISM_IRQ_PWM_LAB_BIT` | `0x0000000a` | Source number 10, which PRIORITY_10 in the interrupt controller ranks |
| `PRISM_IRQ_PWM_LAB_MASK` | `0x00000400` | Bit 10, which enables the source in the interrupt controller |
| `PRISM_IRQ_PWM_LAB_CLAIM_ID` | `0x0000000b` | Claim ID 11, which CURRENT_IRQ returns when it claims the device |

`sdk/target/prism_irq_handlers.h` declares `pwm_lab_irq_handler`.
Replace `local/blink/main.c` with:

```c
#include <stdint.h>
#include "prism_irq_handlers.h"
#include "prism_clocks.h"
#include "prism_memory_map.h"
#include "riscv.h"
#include "trap.h"

volatile uint32_t pwm_lab_events;

void pwm_lab_irq_handler(void)
{
    // Clear the wrap event before the boot service completes the claim.
    PRISM_PWM_LAB->irq_pending = PRISM_PWM_LAB_IRQ_PENDING_WRAP_MASK;
    ++pwm_lab_events;
}

static void puts_uart(const char *text)
{
    while (*text) {
        while (!(PRISM_UART->status & PRISM_UART_STATUS_TX_READY_MASK)) {
        }
        PRISM_UART->tx = (unsigned char)*text++;
    }
}

int main(void)
{
    PRISM_PWM_LAB->ctrl = 0;
    PRISM_PWM_LAB->period = PRISM_PWM_LAB_CLOCK_HZ / 100u; // 100 Hz
    PRISM_PWM_LAB->duty = PRISM_PWM_LAB_CLOCK_HZ / 400u; // 25% duty
    PRISM_PWM_LAB->irq_pending = PRISM_PWM_LAB_IRQ_PENDING_WRAP_MASK;
    PRISM_PWM_LAB->irq_enable = PRISM_PWM_LAB_IRQ_ENABLE_WRAP_MASK;
    PRISM_IRQ->enable_set = PRISM_IRQ_PWM_LAB_MASK;
    fence();
    csr_set(mie, UINT32_C(1) << IRQ_EXTERNAL);
    csr_set(mstatus, UINT32_C(8)); // mstatus.MIE is bit 3
    PRISM_PWM_LAB->ctrl = PRISM_PWM_LAB_CTRL_ENABLE_MASK;
    while (pwm_lab_events < 3u) {
        wfi();
    }
    puts_uart("PWM IRQ PASS\r\n");
    for (;;) {
        wfi();
    }
}
```

Each wrap raises the device's interrupt. The [boot service](glossary.md) reads
CURRENT_IRQ, which returns claim ID 10, and passes it to the application's
generated dispatcher, which calls `pwm_lab_irq_handler`. After the handler
returns, the boot service writes 10 back to CURRENT_IRQ to complete the claim
([interrupt callbacks](firmware.md#interrupt-callbacks)). The handler clears the
device's event first, so the completed source does not interrupt again until the
next wrap. The recurring wrap keeps the loop from waiting on one event that
arrives between its check and WFI.

Run:

```sh
make -C local/blink
make sim configs/duo.toml APP=local/blink/.pio/build/prism/firmware.elf EXPECT='PWM IRQ PASS'
```

Expect `PASS: application UART EXPECT matched` after at least three serviced wraps.

## 7. Connect the board pin and upload

Add this line under `[board.pins]` in `configs/system.toml`:

```toml
pwm_lab = { resource = "jc", bit = 2, output = "mcu.pwm_lab_out" }
```

The supplied system manifest leaves Pmod JC free, and JC signal 2 is contact 3.
The [I2C guide](i2c.md#connect-it-to-board-pins) uses JC signals 0–1, so both fit
on JC together;
[pin rules](fpga.md#4-connect-signals-to-board-pins) explain the sharing. Use a
[Pmod ground contact](fpga.md#pmod-contacts) for your probe. Run:

```sh
make check configs/system.toml
make bitstream configs/system.toml
make program configs/system.toml
make upload configs/system.toml APP=local/blink/.pio/build/prism/firmware.elf PORT=/dev/serial/by-id/YOUR_DEVICE MONITOR=1
```

Replace `YOUR_DEVICE` with J13's port, found as in [Upload an application](uart_upload.md#1-upload-an-application).
Expect `PASS check: …/configs/system.toml`, a bitstream, a `PROGRAMMED:` line, then
the serial monitor printing `PWM IRQ PASS`. JC contact 3 carries a 100-Hz
waveform, high for 2.5 ms of each 10-ms period. Press Ctrl-C to close the monitor.

Every supplied SoC and test SoC reads the memory map. When you finish, delete the
`[peripherals.pwm_lab]` block from `configs/duo.toml` and the `pwm_lab` line from
`configs/system.toml`, then restore the map:

```sh
git restore source/soc/memory.toml
```
