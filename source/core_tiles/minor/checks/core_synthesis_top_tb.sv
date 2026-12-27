`timescale 1ns/1ps

`include "tile_selection.vh"
`include "core_uarch_pkg.vh"
`include "datapath_report_pkg.vh"
`include "cache_fabric_if.vh"
`include "icache_if.vh"
`include "dcache_if.vh"
`include "coherent_bus_if.vh"

// Core-scope gate-level bench for Minor: core_synthesis_top (RTL, or the
// netlist that replaces it) wired to this tile's RTL icache and dcache, which
// answer it with blocking responses, with gate_level_memory behind the caches and
// interrupts held low.
// The cache coherence inputs tie to zero for this private memory fixture.
// +IMAGE supplies the program at RAM_BASE; inactive request payloads trace as zero.
// Compares enabled requests, controls and final backing RAM with the netlist.
// Retirement lanes are zero in both compared runs, because synthesis omits them.
// Run: make gls configs/minor.toml BOUNDARY=core NETLIST=routed PLATFORM=nexys_video
module core_synthesis_top_tb;
    localparam int SIZE_W = $bits(core_uarch_pkg::access_size_t);
    localparam int RETIRED_W = core_uarch_pkg::RETIREMENT_LANES * $bits(datapath_report_pkg::retirement_t);
    localparam int OBSERVED_W = 2 + 32 + 5 + 1 + 32 + SIZE_W + 32 + 32 + SIZE_W + RETIRED_W;

    logic clk;
    logic peripheral_clk;
    logic n_rst;
    real input_delay_ns;
    logic window_done;
    string dump_path;

    icache_if fetch();
    dcache_if data();
    cache_fabric_if bus();
    coherent_bus_if coherent();
    assign coherent.shared = 1'b0;
    assign coherent.upgrade_wait = 1'b0;
    assign coherent.lock_wait = 1'b0;
    assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
    assign coherent.snoop_address = '0;

    logic instruction_read;
    logic instruction_invalidate;
    logic [31:0] instruction_address;
    logic data_request;
    logic data_read;
    logic data_write;
    logic data_lock;
    logic data_lock_wait;
    logic data_snooped;
    logic [31:0] data_snooped_address;
    logic data_halt;
    logic data_clean;
    logic data_probe_accept;
    logic [31:0] data_probe_address;
    logic [SIZE_W-1:0] data_probe_size;
    logic [31:0] data_address;
    logic [31:0] data_write_data;
    logic [SIZE_W-1:0] data_size;
    logic [RETIRED_W-1:0] retired;
    real response_delay_ns;
    logic instruction_invalidate_done;
    logic instruction_hit;
    logic instruction_fault;
    logic [63:0] instruction_beat;
    logic data_clean_done;
    logic data_hit;
    logic [31:0] data_read_data;
    logic data_fault;
    logic data_flushed;
    logic data_writeback_failed;
    logic [31:0] data_writeback_failed_line;

    logic instruction_wait_q;
    logic instruction_error_q;
    logic [63:0] instruction_data_q;
    logic data_wait_q;
    logic data_error_q;
    logic [63:0] data_read_data_q;

    core_synthesis_top dut (
        .clk(clk),
        .n_rst(n_rst),
        .soft_irq(1'b0),
        .timer_irq(1'b0),
        .external_irq(1'b0),
        .instruction_read(instruction_read),
        .instruction_invalidate(instruction_invalidate),
        .instruction_invalidate_done(instruction_invalidate_done),
        .instruction_address(instruction_address),
        .instruction_hit(instruction_hit),
        .instruction_fault(instruction_fault),
        .instruction_beat(instruction_beat),
        .data_read(data_read),
        .data_write(data_write),
        .data_lock(data_lock),
        .data_lock_wait(data_lock_wait),
        .data_snooped(data_snooped),
        .data_snooped_address(data_snooped_address),
        .data_halt(data_halt),
        .data_clean(data_clean),
        .data_clean_done(data_clean_done),
        .data_probe_accept(data_probe_accept),
        .data_probe_address(data_probe_address),
        .data_probe_size(data_probe_size),
        .data_address(data_address),
        .data_write_data(data_write_data),
        .data_size(data_size),
        .data_hit(data_hit),
        .data_read_data(data_read_data),
        .data_fault(data_fault),
        .data_flushed(data_flushed),
        .data_writeback_failed(data_writeback_failed),
        .data_writeback_failed_line(data_writeback_failed_line),
        .retired(retired)
    );

    assign data_request = data_read || data_write;

    assign fetch.read_enable = instruction_read;
    assign fetch.invalidate = instruction_invalidate;
    assign fetch.address = instruction_address;
    assign data.read_enable = data_read;
    assign data.write_enable = data_write;
    assign data.lock = data_lock;
    assign data.halt = data_halt;
    assign data.clean = data_clean;
    assign data.probe_accept = data_probe_accept;
    assign data.probe_address = data_probe_address;
    assign data.probe_size = core_uarch_pkg::access_size_t'(data_probe_size);
    assign data.address = data_address;
    assign data.write_data = data_write_data;
    assign data.size = core_uarch_pkg::access_size_t'(data_size);

    // core_synthesis_top takes blocking responses: the caches defer no miss and
    // answer no paired data access.
    assign fetch.defer_ready = 1'b0;
    assign data.defer_ready = 1'b0;
    assign data.access_id = '0;
    assign data.next_enable = 1'b0;
    assign data.next_write = 1'b0;
    assign data.next_address = '0;
    assign data.next_size = core_memory_pkg::ACCESS_WORD;
    assign data.next_write_data = '0;

    `PRISM_ICACHE_MODULE instruction_cache(clk, n_rst, fetch, bus);
    `PRISM_DCACHE_MODULE data_cache(clk, n_rst, data, bus, coherent);

    // Cache responses depend on the core's requests in the same cycle (the
    // manifest's same_cycle boundary); they reach the core response_delay_ns
    // after they change.
    gate_level_delay #(.WIDTH(170)) cache_responses (
        .delay_ns(response_delay_ns),
        .d({fetch.invalidate_done, fetch.hit, fetch.access_fault, fetch.read_beat,
            data.clean_done, data.hit, data.read_data, data.access_fault, data.flushed, data.writeback_failed,
            data.writeback_failed_line, data.lock_wait, data.snooped, data.snooped_address}),
        .q({instruction_invalidate_done, instruction_hit, instruction_fault, instruction_beat,
            data_clean_done, data_hit, data_read_data, data_fault, data_flushed, data_writeback_failed,
            data_writeback_failed_line, data_lock_wait, data_snooped, data_snooped_address})
    );

    gate_level_memory memory (
        .clk(clk),
        .n_rst(n_rst),
        .instruction_read(bus.instruction_read),
        .instruction_address(bus.instruction_address),
        .instruction_wait(instruction_wait_q),
        .instruction_error(instruction_error_q),
        .instruction_data(instruction_data_q),
        .data_read(bus.data_read),
        .data_write(bus.data_write),
        .data_address(bus.data_address),
        .data_write_data(bus.data_write_data),
        .data_mask(bus.data_mask),
        .data_wait(data_wait_q),
        .data_error(data_error_q),
        .data_read_data(data_read_data_q)
    );

    gate_level_delay #(.WIDTH(132)) responses (
        .delay_ns(input_delay_ns),
        .d({instruction_wait_q, instruction_error_q, instruction_data_q,
            data_wait_q, data_error_q, data_read_data_q}),
        .q({bus.instruction_wait, bus.instruction_error, bus.instruction_data,
            bus.data_wait, bus.data_error, bus.data_read_data})
    );

    gate_level_harness #(.WIDTH(OBSERVED_W), .RETIRED_W(RETIRED_W)) harness (
        .clk(clk),
        .peripheral_clk(peripheral_clk),
        .n_rst(n_rst),
        .input_delay_ns(input_delay_ns),
        .response_delay_ns(response_delay_ns),
        // icache_if/dcache_if request fields are meaningful under their enables.
        // Keep controls visible and zero inactive payloads in the trace only.
        .observed({instruction_read, instruction_invalidate, (instruction_read ? instruction_address : 32'b0),
                   data_read, data_write, data_halt, data_clean, data_probe_accept, data_lock,
                   (data_probe_accept ? data_probe_address : 32'b0),
                   (data_probe_accept ? data_probe_size : {SIZE_W{1'b0}}),
                   (data_request ? data_address : 32'b0),
                   (data_write ? data_write_data : 32'b0),
                   (data_request ? data_size : {SIZE_W{1'b0}}), retired}),
        // Halt with flushed caches and an idle cache bus ends a +RUN_TO_HALT window.
        .halted(data_halt && data.flushed && !bus.instruction_read && !bus.data_read && !bus.data_write),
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
