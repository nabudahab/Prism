`include "coherent_bus_if.vh"
`include "tile_selection.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`include "icache_if.vh"
`include "dcache_if.vh"

// Name of the module that a macro of tile_selection.vh expands to, as a string.
`define SERV_MODULE_NAME(module_name) `"module_name`"

// SERV hart with the tile manifest's caches or transports. State uses clk and
// asynchronous active-low n_rst. RESET_PC supplies the initial PC.
// coherent follows coherent_bus_if.vh alongside the data channel of cache_bus.
//
// serv_hart.sv holds every request until it completes and places its data in byte
// lanes. A channel for which the manifest names the uncached component therefore
// connects straight to cache_bus through a word select, in place of that
// component's module. Such a tile owns no line and answers every snoop as a miss.
// Every other component is connected through icache_if.vh or dcache_if.vh.
module core_tile #(
    parameter int CORE_ID = 0,
    parameter logic [31:0] RESET_PC = 0,
    parameter logic [31:0] HART_ID = CORE_ID
)(
    input logic clk,
    input logic n_rst,
    cache_fabric_if cache_bus,
    coherent_bus_if.cache coherent,
    datapath_report_if.producer report,
    output logic halted,
    output logic flushed,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq
);
    logic instruction_read;
    logic [31:0] instruction_address;
    logic instruction_ready;
    logic instruction_error;
    logic [31:0] instruction_data;
    logic data_read;
    logic data_write;
    logic data_fence;
    logic data_fence_i;
    logic [31:0] data_address;
    logic [3:0] data_select;
    logic [31:0] data_write_data;
    logic access_ready; // The load or store completes on this edge.
    logic data_error;
    logic [31:0] data_read_data;
    // core_tile_tb forces these two, and Verilator forces a constant only when it is public.
    logic writeback_failed /* verilator public_flat_rw */;
    logic [31:0] writeback_failed_line /* verilator public_flat_rw */;
    logic cleaned; // The data cache holds no line that the fence must write back.
    logic invalidated; // The instruction cache has dropped its lines.
    logic data_flushed;

    serv_hart #(.RESET_PC(RESET_PC), .HART_ID(HART_ID)) core (
        .clk(clk), .n_rst(n_rst),
        .instruction_read(instruction_read), .instruction_address(instruction_address),
        .instruction_ready(instruction_ready), .instruction_error(instruction_error),
        .instruction_data(instruction_data),
        .data_read(data_read), .data_write(data_write), .data_fence(data_fence), .data_fence_i(data_fence_i),
        .data_address(data_address), .data_select(data_select), .data_write_data(data_write_data),
        .data_ready(data_fence ? cleaned && (invalidated || !data_fence_i) : access_ready),
        .data_error(data_error), .data_read_data(data_read_data),
        .writeback_failed(writeback_failed), .writeback_failed_line(writeback_failed_line), .report(report),
        .soft_irq(soft_irq), .timer_irq(timer_irq), .external_irq(external_irq), .halted(halted)
    );
    assign flushed = halted && data_flushed && !cache_bus.instruction_read &&
        !cache_bus.data_read && !cache_bus.data_write;

    if (`SERV_MODULE_NAME(`PRISM_ICACHE_MODULE) == "uncached_instruction") begin : direct_fetch
        assign cache_bus.instruction_read = instruction_read;
        assign cache_bus.instruction_address = {instruction_address[31:3], 3'b0};
        assign instruction_ready = !cache_bus.instruction_wait;
        assign instruction_error = cache_bus.instruction_error;
        assign instruction_data = instruction_address[2] ? cache_bus.instruction_data[63:32] :
            cache_bus.instruction_data[31:0];
        assign invalidated = 1'b1;
    end
    else begin : cached_fetch
        icache_if fetch();
        assign fetch.read_enable = instruction_read;
        assign fetch.address = instruction_address;
        assign fetch.defer_ready = 1'b0;
        assign fetch.invalidate = data_fence && data_fence_i && cleaned;
        assign instruction_ready = fetch.hit || fetch.access_fault;
        assign instruction_error = fetch.access_fault;
        assign instruction_data = fetch.read_data;
        assign invalidated = fetch.invalidate_done;
        `PRISM_ICACHE_MODULE instruction_cache(clk, n_rst, fetch, cache_bus);
    end

    if (`SERV_MODULE_NAME(`PRISM_DCACHE_MODULE) == "uncached_data") begin : direct_data
        assign cache_bus.data_read = data_read;
        assign cache_bus.data_write = data_write;
        assign cache_bus.data_address = {data_address[31:3], 3'b0};
        assign cache_bus.data_write_data = {2{data_write_data}};
        assign cache_bus.data_mask = data_address[2] ? {data_select, 4'b0} : {4'b0, data_select};
        assign access_ready = !cache_bus.data_wait;
        assign data_error = cache_bus.data_error;
        assign data_read_data = data_address[2] ? cache_bus.data_read_data[63:32] : cache_bus.data_read_data[31:0];
        assign writeback_failed = 1'b0;
        assign writeback_failed_line = '0;
        assign cleaned = 1'b1;
        assign data_flushed = 1'b1;
        assign coherent.request = coherence_pkg::COHERENT_NONE;
        assign coherent.snoop_response = coherence_pkg::SNOOP_MISS;
        assign coherent.snoop_line = '0;
        assign coherent.lock = 1'b0;
        assign coherent.lock_address = '0;
    end
    else begin : cached_data
        dcache_if data();
        serv_data_port data_port (
            .clk(clk), .n_rst(n_rst), .read(data_read), .write(data_write), .fence(data_fence),
            .address(data_address), .select(data_select), .write_data(data_write_data),
            .ready(access_ready), .error(data_error), .read_data(data_read_data), .cleaned(cleaned),
            .halted(halted), .data(data)
        );
        assign writeback_failed = data.writeback_failed;
        assign writeback_failed_line = data.writeback_failed_line;
        assign data_flushed = data.flushed;
        `PRISM_DCACHE_MODULE data_cache(clk, n_rst, data, cache_bus, coherent);
    end
endmodule
`undef SERV_MODULE_NAME
