`include "mmio_if.vh"
`include "memory_map_pkg.vh"

// One i2c trial: the controller on a 100-MHz MMIO clock, with resolved
// drive-low wires and an edge-decoding 7-bit register target at 0x52. The
// target supplies ACK/NACK and register data and logs bytes, START/STOP and the
// controller's read ACKs; fault drivers hold either wire low. Serial behavior is
// checked from the wires; TRIAL 4 reads dut state only to align an MMIO beat
// with an event edge. Pull-ups are digital with zero rise time; TRIAL 3 also
// delays the controller's SCL falls for one recovery and one two-byte read. Most commands
// use 8/8-cycle phases; TRIAL 2 also checks SCL timing at 500/500, 130/120, 40/200
// and 200/40 (LOW/HIGH), and a stretched ACK clock at 8/40.
// Each trial starts from reset.
// TRIAL 0: reset values, IRQ_ENABLE readback, lane merges, clamps, rejected beats and commands, ABORT while busy.
// TRIAL 1: multi-byte write, repeated START, read ACK/NACK, RX_VALID, NACK events and masking,
// LAST_NACK across STOP, READ with NACK in an owned gap, gap expiry and RECOVER with an unread
// byte, RECOVER in an owned gap.
// TRIAL 2: SCL widths, setup and hold, clock stretching of a data bit and a write ACK, STATUS.SCL
// while stretched, DIVIDER/TIMEOUT/TX_DATA snapshots, owned gap after an in-flight TIMEOUT write.
// TRIAL 3: stuck-line timeouts, RECOVER and its pulse widths under slow SCL falls, bus-free timing
// and BUSY without ACTIVE before START with SCL held low, software-gap timeout with staged
// TX_DATA, ABORT/reset mid-command, BUS_ERROR, read ACK and NACK under slow SCL falls.
// TRIAL 4: events versus same-edge W1C, including a failed repeated START, RX publication versus
// consume, ABORT and STOP on expiry.
// TRIAL 5: COMMAND.LOAD and the DMA request levels through a write and a read.
// Every trial checks tx_request = !BUSY && !RX_VALID and rx_request = RX_VALID on each edge.
// BASE_ADDRESS: memory_map_pkg::I2C_BASE (default) or I2C_BASE + 0x808 (relocated).
// Run: make sim source/soc/peripherals/i2c/component.toml BENCH=i2c_tb
module i2c_trial #(
    parameter logic [31:0] BASE_ADDRESS,
    parameter int TRIAL
) (
    output logic done // high after this trial's PASS line
);
    logic clk = 1'b0;
    // Five nanoseconds per half-cycle gives a 100-MHz clock.
    always #5 clk = !clk;

    mmio_if bus();
    assign bus.clk = clk;
    logic scl_low;
    logic sda_low;
    logic irq;
    logic tx_request;
    logic rx_request;
    logic target_sda_low = 1'b0;
    logic fault_scl_low = 1'b0;
    logic fault_sda_low = 1'b0;
    int scl_fall_cycles = 0; // clk edges before a controller drive pulls SCL low
    int scl_drive_cycles = 0; // clk edges since scl_low rose, saturating
    wire scl_pulled = scl_low && scl_drive_cycles >= scl_fall_cycles;
    wire scl = !(scl_pulled || fault_scl_low);

    // Models the SCL fall time of a loaded bus: the wire reads low
    // scl_fall_cycles edges after the controller requests it, and rises at
    // once on release. Zero makes the wire follow scl_low directly.
    always @(posedge clk) begin
        if (!scl_low) begin
            scl_drive_cycles <= 0;
        end
        else if (scl_drive_cycles < scl_fall_cycles) begin
            scl_drive_cycles <= scl_drive_cycles + 1;
        end
    end
    wire sda = !(sda_low || target_sda_low || fault_sda_low);

    i2c #(.BASE_ADDRESS(BASE_ADDRESS)) dut (
        .bus(bus),
        .scl_in(scl),
        .sda_in(sda),
        .scl_low(scl_low),
        .sda_low(sda_low),
        .irq(irq),
        .tx_request(tx_request),
        .rx_request(rx_request)
    );

    // The request levels follow the state that STATUS reports.
    always @(negedge clk) begin
        if (bus.n_rst) begin
            check(tx_request == (!dut.busy && !dut.rx_valid) && rx_request == dut.rx_valid,
                  "DMA request levels disagree with BUSY and RX_VALID");
        end
    end

    localparam int TX_DATA = 'h00;
    localparam int RX_DATA = 'h04;
    localparam int COMMAND = 'h08;
    localparam int STATUS = 'h0c;
    localparam int DIVIDER = 'h10;
    localparam int TIMEOUT = 'h14;
    localparam int IRQ_ENABLE = 'h18;
    localparam int IRQ_PENDING = 'h1c;
    localparam logic [31:0] START = 1;
    localparam logic [31:0] STOP = 2;
    localparam logic [31:0] WRITE = 4;
    localparam logic [31:0] READ = 8;
    localparam logic [31:0] NACK = 16;
    localparam logic [31:0] RECOVER = 32;
    localparam logic [31:0] ABORT = 64;
    localparam logic [31:0] DONE_EVENT = 1;
    localparam logic [31:0] NACK_EVENT = 2;
    localparam logic [31:0] TIMEOUT_EVENT = 4;
    localparam logic [31:0] BUS_ERROR_EVENT = 8;
    localparam logic [31:0] ABORTED_EVENT = 16;
    localparam logic [31:0] ALL_EVENTS = 31; // five defined event bits
    localparam logic [31:0] IDLE_STATUS = 48; // synchronized SCL/SDA high

    typedef enum {TARGET_RX, TARGET_TX, TARGET_IGNORE} target_state_t;
    target_state_t target_state = TARGET_RX;
    bit target_enabled = 1'b1;
    bit target_reset = 1'b1;
    bit nack_address = 1'b0;
    int nack_data_index = -1;
    bit previous_scl = 1'b1;
    bit previous_sda = 1'b1;
    bit addressed = 1'b0;
    bit target_active = 1'b0;
    bit address_byte = 1'b1;
    bit read_direction = 1'b0;
    bit ack_byte = 1'b0;
    int target_bits = 0;
    int data_index = 0;
    logic [7:0] received = 0;
    logic [7:0] register_pointer = 0;
    logic [7:0] registers [256];
    logic [7:0] observed_bytes [256];
    bit observed_read_acks [256];
    int observed_count = 0;
    int read_ack_count = 0;
    int start_count = 0;
    int stop_count = 0;
    int wire_stop_count = 0;
    int rising_count = 0;
    int cycle_count = 0;
    int last_rise = 0;
    int last_fall = 0;
    int minimum_low = 0;
    int minimum_high = 0;
    int minimum_setup = 0;
    int last_data_change = 0;
    int start_cycle = 0;
    bit start_hold_pending = 0;
    int measured_period = 0;
    bit timing_check = 1'b0;

    task automatic check(input bit condition, input string message);
        if (!condition) begin
            $fatal(1, "trial=%0d base=%08x cycle=%0d: %s", TRIAL, BASE_ADDRESS, cycle_count, message);
        end
    endtask

    // Sample wire edges halfway between controller clock edges. Target SDA
    // changes follow physical falling SCL edges and remain stable while high.
    always @(negedge clk) begin
        cycle_count = cycle_count + 1;
        if (previous_scl && scl && !previous_sda && sda) begin
            wire_stop_count = wire_stop_count + 1;
        end
        if (!previous_scl && scl) begin
            rising_count = rising_count + 1;
            if (timing_check && last_fall != 0) begin
                check(cycle_count - last_fall >= minimum_low, "SCL low width below programmed minimum");
            end
            if (timing_check) begin
                check(cycle_count - last_data_change >= minimum_setup, "SDA setup before SCL rise");
            end
            if (last_rise != 0) begin
                measured_period = cycle_count - last_rise;
            end
            last_rise = cycle_count;
        end
        if (previous_scl && !scl) begin
            if (timing_check && last_rise != 0) begin
                check(cycle_count - last_rise >= minimum_high, "SCL high width below programmed minimum");
            end
            if (timing_check && start_hold_pending) begin
                check(cycle_count - start_cycle >= minimum_high, "START hold before SCL falls");
            end
            start_hold_pending = 0;
            last_fall = cycle_count;
        end

        if (target_reset || !target_enabled) begin
            target_sda_low = 1'b0;
            target_active = 1'b0;
            target_bits = 0;
            addressed = 1'b0;
        end
        else if (previous_scl && scl && previous_sda && !sda) begin
            if (timing_check && target_active) begin
                check(cycle_count - last_rise >= minimum_low, "repeated START setup while SCL high");
            end
            start_cycle = cycle_count;
            start_hold_pending = 1;
            start_count = start_count + 1;
            target_active = 1'b1;
            target_state = TARGET_RX;
            target_sda_low = 1'b0;
            target_bits = 0;
            received = 0;
            address_byte = 1'b1;
            addressed = 1'b0;
            data_index = 0;
        end
        else if (previous_scl && scl && !previous_sda && sda) begin
            if (timing_check) begin
                check(cycle_count - last_rise >= minimum_high, "STOP setup while SCL high");
            end
            stop_count = stop_count + 1;
            target_active = 1'b0;
            target_sda_low = 1'b0;
        end
        else if (target_active) begin
            if (!previous_scl && scl) begin
                if (target_state == TARGET_RX) begin
                    if (target_bits < 8) begin
                        received = {received[6:0], sda};
                        target_bits = target_bits + 1;
                        if (target_bits == 8) begin
                            check(observed_count < 256, "target byte log overflow");
                            observed_bytes[observed_count] = received;
                            observed_count = observed_count + 1;
                            if (address_byte) begin
                                addressed = received[7:1] == 7'h52 && !nack_address;
                                read_direction = received[0];
                                ack_byte = addressed;
                            end
                            else begin
                                ack_byte = addressed && data_index != nack_data_index;
                                if (ack_byte) begin
                                    if (data_index == 0) begin
                                        register_pointer = received;
                                    end
                                    else begin
                                        registers[register_pointer] = received;
                                        register_pointer = register_pointer + 1'b1;
                                    end
                                end
                                data_index = data_index + 1;
                            end
                        end
                    end
                    else begin
                        target_bits = 9;
                    end
                end
                else if (target_state == TARGET_TX) begin
                    if (target_bits < 8) begin
                        target_bits = target_bits + 1;
                    end
                    else begin
                        check(read_ack_count < 256, "target ACK log overflow");
                        observed_read_acks[read_ack_count] = !sda;
                        read_ack_count = read_ack_count + 1;
                        target_bits = 9;
                    end
                end
            end
            if (previous_scl && !scl) begin
                if (target_state == TARGET_RX) begin
                    if (target_bits == 8) begin
                        target_sda_low = ack_byte;
                    end
                    else if (target_bits == 9) begin
                        target_sda_low = 1'b0;
                        target_bits = 0;
                        received = 0;
                        if (address_byte) begin
                            address_byte = 1'b0;
                            if (!addressed) begin
                                target_state = TARGET_IGNORE;
                            end
                            else if (read_direction) begin
                                target_state = TARGET_TX;
                                target_sda_low = !registers[register_pointer][7];
                            end
                        end
                    end
                end
                else if (target_state == TARGET_TX) begin
                    if (target_bits == 8) begin
                        target_sda_low = 1'b0;
                    end
                    else if (target_bits == 9) begin
                        target_bits = 0;
                        register_pointer = register_pointer + 1'b1;
                        if (observed_read_acks[read_ack_count - 1]) begin
                            target_sda_low = !registers[register_pointer][7];
                        end
                        else begin
                            target_state = TARGET_IGNORE;
                            target_sda_low = 1'b0;
                        end
                    end
                    else begin
                        target_sda_low = !registers[register_pointer][7 - target_bits];
                    end
                end
            end
        end
        if (previous_sda != !(sda_low || target_sda_low || fault_sda_low)) begin
            last_data_change = cycle_count;
        end
        previous_scl = scl;
        previous_sda = !(sda_low || target_sda_low || fault_sda_low);
    end

    task automatic cycles(input int count);
        repeat (count) begin
            @(posedge clk);
            #1;
        end
    endtask

    task automatic reset_controller;
        @(negedge clk);
        bus.valid = 1'b0;
        bus.n_rst = 1'b0;
        target_reset = 1'b1;
        cycles(4);
        check(!scl_low && !sda_low && !irq, "reset must release drive requests and IRQ");
        @(negedge clk);
        bus.n_rst = 1'b1;
        target_reset = 1'b0;
        cycles(6);
    endtask

    task automatic access_beat(
        input bit writing,
        input logic [31:0] address,
        input logic [7:0] mask,
        input logic [63:0] value,
        input bit expected_error,
        output logic [63:0] result
    );
        @(negedge clk);
        bus.valid = 1'b1;
        bus.write = writing;
        bus.address = address;
        bus.byte_enable = mask;
        bus.write_data = value;
        #1;
        check(bus.ready, "MMIO must complete immediately");
        check(bus.error == expected_error,
              $sformatf("MMIO error address=%08x mask=%02x write=%0d value=%016x expected=%0d got=%0d",
                        address, mask, writing, value, expected_error, bus.error));
        result = bus.read_data;
        if (expected_error) begin
            check(result == 0, "error completion must return zero");
        end
        @(posedge clk);
        #1;
        @(negedge clk);
        bus.valid = 1'b0;
    endtask

    task automatic write_register(
        input int offset,
        input logic [31:0] value,
        input logic [3:0] mask = 4'hf,
        input bit expected_error = 1'b0
    );
        logic [63:0] unused;
        access_beat(1'b1, (BASE_ADDRESS + 32'(offset)) & 32'hfffffff8,
                    offset[2] ? {mask, 4'b0} : {4'b0, mask},
                    offset[2] ? {value, 32'b0} : {32'b0, value}, expected_error, unused);
    endtask

    task automatic read_register(
        input int offset,
        output logic [31:0] value,
        input logic [3:0] mask = 4'hf
    );
        logic [63:0] result;
        access_beat(1'b0, (BASE_ADDRESS + 32'(offset)) & 32'hfffffff8,
                    offset[2] ? {mask, 4'b0} : {4'b0, mask}, 0, 1'b0, result);
        value = offset[2] ? result[63:32] : result[31:0];
    endtask

    task automatic expect_register(input int offset, input logic [31:0] expected);
        logic [31:0] value;
        read_register(offset, value);
        check(value == expected, $sformatf("register %02x expected=%08x got=%08x", offset, expected, value));
    endtask

    task automatic clear_events;
        write_register(IRQ_PENDING, ALL_EVENTS);
        expect_register(IRQ_PENDING, 0);
    endtask

    task automatic configure_fast(input int timeout_value = 100000);
        write_register(DIVIDER, 32'h0008_0008);
        write_register(TIMEOUT, 32'(timeout_value));
    endtask

    task automatic finish_command(input logic [31:0] events, input bit owned = 1'b0);
        logic [31:0] status_value;
        int polls;
        polls = 0;
        do begin
            read_register(STATUS, status_value);
            polls = polls + 1;
            check(polls < 600000, "command does not complete within bench bound");
        end while (status_value[0]);
        check(status_value[1] == owned, "ACTIVE ownership after completion");
        expect_register(IRQ_PENDING, events);
        if (owned) begin
            check(scl_low && !sda_low, "held bus must hold SCL low and release SDA");
        end
        else begin
            check(!scl_low && !sda_low, "terminal command must release both outputs");
        end
    endtask

    task automatic send_byte(input logic [7:0] value, input logic [31:0] command_value,
                             input logic [31:0] events = DONE_EVENT);
        clear_events();
        write_register(TX_DATA, {24'b0, value});
        write_register(COMMAND, command_value);
        finish_command(events, !(|(command_value & STOP)));
    endtask

    `include "i2c_tb_registers.svh"

    `include "i2c_tb_transactions.svh"

    `include "i2c_tb_timing.svh"

    `include "i2c_tb_faults.svh"

    `include "i2c_tb_races.svh"

    `include "i2c_tb_dma.svh"

    initial begin
        done = 1'b0;
        bus.n_rst = 0;
        bus.valid = 0;
        bus.write = 0;
        bus.address = BASE_ADDRESS;
        bus.byte_enable = 0;
        bus.write_data = 0;
        for (int index = 0; index < 256; index++) begin
            registers[index] = 8'(index);
        end
        reset_controller();
        case (TRIAL)
            0: begin
                register_tests();
            end

            1: begin
                transaction_tests();
            end

            2: begin
                timing_tests();
            end

            3: begin
                fault_tests();
            end

            4: begin
                race_tests();
            end

            5: begin
                dma_tests();
            end

            default: begin
                $fatal(1, "unknown TRIAL");
            end
        endcase
        $display("PASS: I2C trial=%0d base=%08x bytes=%0d starts=%0d stops=%0d", TRIAL,
                 BASE_ADDRESS, observed_count, start_count, stop_count);
        done = 1'b1;
    end
endmodule

// Six independently reset I2C fixtures run at the default and relocated addresses. The
// adjacent i2c_tb_<case>.svh files drive registers, transactions, timing, faults, races
// and DMA request levels against the shared wire-level target.
// Run: make sim source/soc/peripherals/i2c/component.toml BENCH=i2c_tb
module i2c_tb;
    localparam int TRIALS = 6;
    // Eight-byte aligned with bit 3 set, so the 32-byte register window crosses a
    // 32-byte boundary; it stays inside the map's 4-KiB i2c region.
    localparam logic [31:0] RELOCATED_BASE = memory_map_pkg::I2C_BASE + 32'h808;

    logic [TRIALS-1:0] default_done;
    logic [TRIALS-1:0] relocated_done;

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        i2c_trial #(
            .BASE_ADDRESS(memory_map_pkg::I2C_BASE),
            .TRIAL(trial)
        ) default_base (
            .done(default_done[trial])
        );

        i2c_trial #(
            .BASE_ADDRESS(RELOCATED_BASE),
            .TRIAL(trial)
        ) relocated_base (
            .done(relocated_done[trial])
        );
    end

    initial begin
        wait (&default_done && &relocated_done);
        $display("PASS: I2C trials 0-%0d at bases %08x and %08x", TRIALS - 1,
                 memory_map_pkg::I2C_BASE, RELOCATED_BASE);
        $finish;
    end

    // 200 ms of simulated time at 1 ns per unit bounds the slowest trial.
    initial begin
        #200000000;
        $fatal(1, "bench watchdog expired");
    end
endmodule
