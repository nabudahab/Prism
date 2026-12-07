`timescale 1ns/1ps
`include "tile_selection.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "datapath_report_if.vh"
`ifdef PRISM_HAS_DCACHE
`include "dcache_uarch_pkg.vh"
`endif

// Hazard3 core_tile with selected caches and a delayed local ROM/RAM model.
// masked_wfi: timer wake, ordinary masked wait and opt-in terminal cleanup.
// CASE="" and CASE="masked_wfi" run the shared case. PROGRAM stays zero;
// the tile's inactive retirement report requires signatures for program checks.
// Run: make sim verification/configs/hazard3.toml BENCH=core_tile_tb.sv
module core_tile_tb #(
    parameter bit PROGRAM = 0,
    parameter string CASE = ""
);
    `include "core_tile_tb_masked_wfi.svh"

    initial begin
        assert (!PROGRAM && (CASE == "" || CASE == "masked_wfi"))
        else begin
            $fatal(1, "Select the masked_wfi case with PROGRAM=0");
        end
        wait (masked_wfi.done);
        $display("PASS core_tile_tb CASE=masked_wfi");
        $finish;
    end
endmodule
