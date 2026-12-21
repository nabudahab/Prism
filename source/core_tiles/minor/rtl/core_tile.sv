`include "tile_selection.vh"
`include "core_uarch_pkg.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`include "dcache_if.vh"
`include "icache_if.vh"
`include "coherent_bus_if.vh"

// Minor datapath and the tile-selected caches on clk and asynchronous
// active-low n_rst. RESET_PC selects the first fetch; HART_ID (default
// CORE_ID) supplies mhartid. Tie unused synchronous IRQ inputs low;
// cache_fabric_if.vh defines transfers and coherent follows coherent_bus_if.vh
// (a private fabric ties its inputs low). report must provide at least
// RETIREMENT_LANES lanes: the core publishes up to that many records per cycle.
module core_tile #(
    parameter int CORE_ID = 0,
    parameter logic [31:0] RESET_PC = 0,
    parameter logic [31:0] HART_ID = CORE_ID
) (
    input  logic clk,
    input  logic n_rst,
    cache_fabric_if cache_bus,
    coherent_bus_if.cache coherent,
    datapath_report_if.producer report,
    // halted rises once the opt-in simulation stop on masked WFI has held the
    // memory unit and drained its committed stores, and stays high until reset.
    // flushed rises later, after the resulting cache cleanup and fabric drain.
    output logic halted,
    output logic flushed,
    input  logic soft_irq,
    input  logic timer_irq,
    input  logic external_irq
);
`ifndef SYNTHESIS
    // A narrower report would drop records of instructions that commit together.
    initial begin
        if ($size(report.retired) < core_uarch_pkg::RETIREMENT_LANES) begin
            $fatal(1, "report has %0d lanes; the core publishes RETIREMENT_LANES=%0d records per cycle",
                $size(report.retired), core_uarch_pkg::RETIREMENT_LANES);
        end
    end
`endif

    icache_if fetch();
    dcache_if data();
    datapath #(
        .RESET_PC(RESET_PC),
        .HART_ID(HART_ID)
    ) core (
        .clk(clk),
        .n_rst(n_rst),
        .icache(fetch),
        .dcache(data),
        .report(report),
        .soft_irq(soft_irq),
        .timer_irq(timer_irq),
        .external_irq(external_irq)
    );
    `PRISM_ICACHE_MODULE instruction_cache(clk, n_rst, fetch, cache_bus);
    `PRISM_DCACHE_MODULE data_cache(clk, n_rst, data, cache_bus, coherent);
    assign halted = data.halt;

    // Outstanding I refills must drain as well as dirty D writebacks. The
    // front end keeps up to FETCH1_FETCH_LIMIT line requests queued after the
    // halt. fetch.read_enable is high while one waits to be looked up, and
    // instruction_read stays high from the edge that defers a miss until the
    // last refill ends.
    assign flushed = data.flushed && !fetch.read_enable && !cache_bus.instruction_read && !cache_bus.data_read &&
        !cache_bus.data_write && coherent.request == coherence_pkg::COHERENT_NONE;
endmodule
