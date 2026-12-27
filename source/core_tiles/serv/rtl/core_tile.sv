`include "coherent_bus_if.vh"
`include "tile_selection.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`include "icache_if.vh"
`include "dcache_if.vh"

// SERV hart with the tile manifest's caches or transports. State uses clk and
// asynchronous active-low n_rst. RESET_PC supplies the initial PC.
// coherent follows coherent_bus_if.vh alongside the data channel of cache_bus.
//
// serv_hart.sv holds every request until it completes and keeps data in byte
// lanes, as the direct connection of icache_if.vh and dcache_if.vh requires. A
// channel whose component declares that connection runs with DIRECT = 1.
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
`ifdef PRISM_DCACHE_DIRECT
    localparam bit DIRECT_DATA = 1'b1;
`else
    localparam bit DIRECT_DATA = 1'b0;
`endif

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
    logic cleaned; // The data cache has finished the fence's clean.

    icache_if fetch();
    dcache_if data();
    serv_hart #(.RESET_PC(RESET_PC), .HART_ID(HART_ID)) core (
        .clk(clk), .n_rst(n_rst),
        .instruction_read(fetch.read_enable), .instruction_address(fetch.address),
        .instruction_ready(fetch.hit || fetch.access_fault), .instruction_error(fetch.access_fault),
        .instruction_data(fetch.read_data),
        .data_read(data_read), .data_write(data_write), .data_fence(data_fence), .data_fence_i(data_fence_i),
        .data_address(data_address), .data_select(data_select), .data_write_data(data_write_data),
        .data_ready(data_fence ? cleaned && (fetch.invalidate_done || !data_fence_i) : access_ready),
        .data_error(data_error), .data_read_data(data_read_data),
        .writeback_failed(data.writeback_failed), .writeback_failed_line(data.writeback_failed_line),
        .report(report), .soft_irq(soft_irq), .timer_irq(timer_irq), .external_irq(external_irq), .halted(halted)
    );
    assign fetch.defer_ready = 1'b0;
    assign fetch.invalidate = data_fence && data_fence_i && cleaned; // FENCE.I cleans first.

    serv_data_port #(.DIRECT(DIRECT_DATA)) data_port (
        .clk(clk), .n_rst(n_rst), .read(data_read), .write(data_write), .fence(data_fence),
        .address(data_address), .select(data_select), .write_data(data_write_data),
        .ready(access_ready), .error(data_error), .read_data(data_read_data), .cleaned(cleaned),
        .halted(halted), .data(data)
    );

`ifdef PRISM_ICACHE_DIRECT
    `PRISM_ICACHE_MODULE #(.DIRECT(1'b1)) instruction_cache(clk, n_rst, fetch, cache_bus);
`else
    `PRISM_ICACHE_MODULE instruction_cache(clk, n_rst, fetch, cache_bus);
`endif
`ifdef PRISM_DCACHE_DIRECT
    `PRISM_DCACHE_MODULE #(.DIRECT(1'b1)) data_cache(clk, n_rst, data, cache_bus, coherent);
`else
    `PRISM_DCACHE_MODULE data_cache(clk, n_rst, data, cache_bus, coherent);
`endif
    assign flushed = halted && data.flushed && !cache_bus.instruction_read &&
        !cache_bus.data_read && !cache_bus.data_write;
endmodule
