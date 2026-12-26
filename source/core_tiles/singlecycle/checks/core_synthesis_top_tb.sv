`include "coherent_bus_if.vh"
`timescale 1ns/1ps

`include "tile_selection.vh"
`include "memory_map_pkg.vh"
`include "core_uarch_pkg.vh"
`include "datapath_report_pkg.vh"
`include "cache_fabric_if.vh"
`include "icache_if.vh"
`include "dcache_if.vh"

// Singlecycle core_synthesis_top with the tile's selected cache components
// and gate_level_memory. Interrupts are held low. CASE selects the stimulus in
// core_synthesis_top_tb_<case>.svh, which drives clk, n_rst and both response
// delays:
// - gate_level: gate_level_harness runs the +IMAGE program from RAM_BASE and
//   compares enabled requests, controls and final backing RAM with the netlist.
// - atomics: needs A in the isa of source/core_tiles/singlecycle/core.toml.
//   Runs verification/programs/rv32a.S and checks that the core halts, that a
//   write completes under the line lock and the final RAM words.
// Run: make gls verification/configs/singlecycle.toml BOUNDARY=core NETLIST=routed PLATFORM=nexys_video
// Run: make sim verification/configs/singlecycle.toml BENCH=source/core_tiles/singlecycle/checks/core_synthesis_top_tb.sv CASE=atomics
module core_synthesis_top_tb #(
    parameter string CASE = "gate_level"
);
    localparam int SIZE_W = $bits(core_uarch_pkg::access_size_t);
    localparam int RETIRED_W = $bits(datapath_report_pkg::retirement_t);

    logic clk;
    logic n_rst;
    real input_delay_ns;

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
    logic instruction_invalidate_done;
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
    logic data_clean_done;
    logic data_probe_accept;
    logic [31:0] data_probe_address;
    logic [SIZE_W-1:0] data_probe_size;
    logic [31:0] data_address;
    logic [31:0] data_write_data;
    logic [SIZE_W-1:0] data_size;
    logic halted;
    logic invalidate_instruction;
    logic [RETIRED_W-1:0] retired;
    real response_delay_ns;
    logic instruction_hit;
    logic instruction_fault;
    logic [31:0] instruction_data;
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
        .instruction_read(instruction_read),
        .instruction_invalidate(instruction_invalidate),
        .instruction_invalidate_done(instruction_invalidate_done),
        .instruction_address(instruction_address),
        .instruction_hit(instruction_hit),
        .instruction_fault(instruction_fault),
        .instruction_data(instruction_data),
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
        .soft_irq(1'b0),
        .timer_irq(1'b0),
        .external_irq(1'b0),
        .halted(halted),
        .invalidate_instruction(invalidate_instruction),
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

    // Singlecycle waits for each fetch and each access, so the caches answer
    // one request at a time.
    assign fetch.defer_ready = 1'b0;
    assign data.defer_ready = 1'b0;
    assign data.access_id = '0;
    assign data.next_enable = 1'b0;
    assign data.next_write = 1'b0;
    assign data.next_address = '0;
    assign data.next_size = core_uarch_pkg::access_size_t'('0);
    assign data.next_write_data = '0;

    `PRISM_ICACHE_MODULE instruction_cache(clk, n_rst, fetch, bus);
    `PRISM_DCACHE_MODULE data_cache(clk, n_rst, data, bus, coherent);

    // Adapter responses depend on the core's requests in the same cycle (the
    // manifests' same_cycle boundary); they reach the core response_delay_ns
    // after they change.
    gate_level_delay #(.WIDTH(138)) adapter_responses (
        .delay_ns(response_delay_ns),
        .d({fetch.invalidate_done, data.clean_done, fetch.hit, fetch.access_fault, fetch.read_data, data.hit, data.read_data,
            data.access_fault, data.flushed, data.writeback_failed, data.writeback_failed_line,
            data.lock_wait, data.snooped, data.snooped_address}),
        .q({instruction_invalidate_done, data_clean_done, instruction_hit, instruction_fault, instruction_data, data_hit, data_read_data,
            data_fault, data_flushed, data_writeback_failed, data_writeback_failed_line,
            data_lock_wait, data_snooped, data_snooped_address})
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

    // A halted core with flushed caches and an idle cache bus ends a run.
    logic run_complete;
    assign run_complete = halted && data.flushed && !bus.instruction_read && !bus.data_read && !bus.data_write;

    if (CASE == "gate_level") begin : gate_level
        `include "core_synthesis_top_tb_gate_level.svh"
    end
    else if (CASE == "atomics") begin : atomics
        `include "core_synthesis_top_tb_atomics.svh"
    end
endmodule
