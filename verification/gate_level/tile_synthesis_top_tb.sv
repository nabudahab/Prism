`timescale 1ns/1ps

`include "tile_selection.vh"
`include "datapath_report_pkg.vh"

// Tile-scope gate-level bench: tile_synthesis_top (RTL, or the netlist that
// replaces it) against gate_level_memory, +IMAGE program at RAM_BASE,
// interrupts held low. Inactive request payloads trace as zero.
// Compares enabled requests, controls and final RAM.
// Run: make gls configs/base.toml BOUNDARY=tile NETLIST=routed PLATFORM=nexys_video
module tile_synthesis_top_tb;
    localparam int RETIRED_W = `PRISM_RETIREMENT_LANES * $bits(datapath_report_pkg::retirement_t);

    logic clk;
    logic peripheral_clk;
    logic n_rst;
    real input_delay_ns;
    logic window_done;
    string dump_path;

    logic instruction_read;
    logic [31:0] instruction_address;
    logic data_request;
    logic data_read;
    logic data_write;
    logic [31:0] data_address;
    logic [63:0] data_write_data;
    logic [7:0] data_mask;
    logic halted;
    logic flushed;
    logic [RETIRED_W-1:0] retired;

    // Registered memory responses, then the same values as the wrapper sees
    // them a quarter period later (the registered boundary profile).
    logic instruction_wait_q;
    logic instruction_error_q;
    logic [63:0] instruction_data_q;
    logic data_wait_q;
    logic data_error_q;
    logic [63:0] data_read_data_q;
    logic instruction_wait;
    logic instruction_error;
    logic [63:0] instruction_data;
    logic data_wait;
    logic data_error;
    logic [63:0] data_read_data;

    assign data_request = data_read || data_write;

    tile_synthesis_top dut (
        .clk(clk),
        .n_rst(n_rst),
        .soft_irq(1'b0),
        .timer_irq(1'b0),
        .external_irq(1'b0),
        .instruction_read(instruction_read),
        .instruction_address(instruction_address),
        .instruction_wait(instruction_wait),
        .instruction_error(instruction_error),
        .instruction_data(instruction_data),
        .data_read(data_read),
        .data_write(data_write),
        .data_address(data_address),
        .data_write_data(data_write_data),
        .data_mask(data_mask),
        .data_wait(data_wait),
        .data_error(data_error),
        .data_read_data(data_read_data),
        .halted(halted),
        .flushed(flushed),
        .retired(retired)
    );

    gate_level_memory memory (
        .clk(clk),
        .n_rst(n_rst),
        .instruction_read(instruction_read),
        .instruction_address(instruction_address),
        .instruction_wait(instruction_wait_q),
        .instruction_error(instruction_error_q),
        .instruction_data(instruction_data_q),
        .data_read(data_read),
        .data_write(data_write),
        .data_address(data_address),
        .data_write_data(data_write_data),
        .data_mask(data_mask),
        .data_wait(data_wait_q),
        .data_error(data_error_q),
        .data_read_data(data_read_data_q)
    );

    gate_level_delay #(.WIDTH(132)) responses (
        .delay_ns(input_delay_ns),
        .d({instruction_wait_q, instruction_error_q, instruction_data_q,
            data_wait_q, data_error_q, data_read_data_q}),
        .q({instruction_wait, instruction_error, instruction_data,
            data_wait, data_error, data_read_data})
    );

    gate_level_harness #(.WIDTH(1 + 32 + 2 + 32 + 64 + 8 + 2 + RETIRED_W), .RETIRED_W(RETIRED_W)) harness (
        .clk(clk),
        .peripheral_clk(peripheral_clk),
        .n_rst(n_rst),
        .input_delay_ns(input_delay_ns),
        // cache_fabric_if qualifies addresses and masks on either data enable;
        // write payloads matter on writes. Controls remain visible every cycle.
        .observed({instruction_read, (instruction_read ? instruction_address : 32'b0),
                   data_read, data_write, (data_request ? data_address : 32'b0),
                   (data_write ? data_write_data : 64'b0), (data_request ? data_mask : 8'b0),
                   halted, flushed, retired}),
        .halted(halted && flushed), // halt with flushed caches ends a +RUN_TO_HALT window
        .load_done(1'b1),
        .load_ready(),
        .window_done(window_done)
    );

    // The memory image at the end of the window goes to +DUMP.
    always @(posedge window_done) begin
        if ($value$plusargs("DUMP=%s", dump_path)) begin
            memory.dump(dump_path);
        end
        $finish;
    end
endmodule
