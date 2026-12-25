`include "coherent_bus_if.vh"
`include "tile_selection.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`include "icache_if.vh"
`include "dcache_if.vh"

// SERV hart with the tile manifest's caches or transports. State uses clk and
// asynchronous active-low n_rst. RESET_PC supplies the initial PC.
// coherent follows coherent_bus_if.vh alongside the data channel of cache_bus.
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
    icache_if fetch();
    dcache_if data();
    serv_hart #(.RESET_PC(RESET_PC), .HART_ID(HART_ID)) core (
        .clk(clk), .n_rst(n_rst), .fetch(fetch), .data(data), .report(report),
        .soft_irq(soft_irq), .timer_irq(timer_irq), .external_irq(external_irq), .halted(halted)
    );
    `PRISM_ICACHE_MODULE instruction_cache(clk, n_rst, fetch, cache_bus);
    `PRISM_DCACHE_MODULE data_cache(clk, n_rst, data, cache_bus, coherent);
    assign flushed = halted && data.flushed && !cache_bus.instruction_read &&
        !cache_bus.data_read && !cache_bus.data_write;
endmodule
