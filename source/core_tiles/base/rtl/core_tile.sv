`include "tile_selection.vh"
`include "core_uarch_pkg.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`include "dcache_if.vh"
`include "icache_if.vh"
`include "coherent_bus_if.vh"

// Base datapath and tile-selected caches share clk and asynchronous low n_rst.
// RESET_PC selects the reset fetch; HART_ID (default CORE_ID) supplies mhartid.
// core_uarch_pkg owns the ISA; EXTENSIONS must equal its derived mask.
// Tie unused synchronous IRQ inputs low; cache_fabric_if.vh defines transfers.
// The coherence port follows coherent_bus_if.vh; a private fabric ties its inputs low.
module core_tile #(
    parameter int CORE_ID = 0,
    parameter logic [31:0] RESET_PC = 0,
    parameter logic [31:0] HART_ID = CORE_ID,
    parameter logic [25:0] EXTENSIONS = core_uarch_pkg::ISA_EXTENSIONS
) (
    input logic clk,
    input logic n_rst,
    cache_fabric_if cache_bus,
    coherent_bus_if.cache coherent,
    datapath_report_if.producer report,
    // halted latches when the opt-in simulation stop on masked WFI is detected;
    // flushed rises after the resulting cache cleanup and fabric drain.
    output logic halted,
    output logic flushed,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq
);
    if (EXTENSIONS != core_uarch_pkg::ISA_EXTENSIONS) begin : inconsistent_uarch
        $error("EXTENSIONS is derived from core_uarch_pkg; edit that package instead");
    end
    icache_if fetch();
    dcache_if data();
    datapath #(.PC_INIT(RESET_PC),
        .HART_ID(HART_ID), .EXTENSIONS(EXTENSIONS))
        core(.clk(clk), .n_rst(n_rst), .icache(fetch), .dcache(data),
        .soft_irq(soft_irq), .timer_irq(timer_irq), .external_irq(external_irq));
    `PRISM_ICACHE_MODULE instruction_cache(clk, n_rst, fetch, cache_bus);
    `PRISM_DCACHE_MODULE data_cache(clk, n_rst, data, cache_bus, coherent);
    assign halted = data.halt;

    // A final outstanding I refill must drain as well as dirty D writebacks.
    assign flushed = data.flushed && !cache_bus.instruction_read && !cache_bus.data_read && !cache_bus.data_write &&
        coherent.request == coherence_pkg::COHERENT_NONE;
    // The simulation observer publishes one scalar record in lane zero.
    // A build without PRISM_RETIREMENT_RECORDS ties the core's report to zero.
    always_comb begin
        report.retired = '0;
        report.retired[0] = core.retired;
    end
endmodule
