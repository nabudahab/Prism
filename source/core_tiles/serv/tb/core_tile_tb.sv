`timescale 1ns/1ps
`include "tile_selection.vh"
`include "memory_map_pkg.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "datapath_report_if.vh"
`ifdef PRISM_HAS_DCACHE
`include "dcache_uarch_pkg.vh"
`endif

// SERV core_tile with the tile's selected transports and a delayed local memory.
// PROGRAM selects the RAM-image harness that Prism compares with Spike.
// CASE="" runs traps, interrupts, CSR updates, counters, encodings and the shared masked_wfi fixture;
// CASE="masked_wfi" runs only that fixture.
// Run: make sim source/core_tiles/serv/core.toml
module core_tile_tb #(
    parameter bit PROGRAM = 0,
    parameter string CASE = ""
);
    if (PROGRAM) begin : program_case
        `include "core_tile_tb_program.svh"
    end

    if (!PROGRAM && CASE == "") begin : traps
        `include "core_tile_tb_traps.svh"
    end

    if (!PROGRAM && CASE == "") begin : interrupts
        `include "core_tile_tb_interrupts.svh"
    end

    if (!PROGRAM && CASE == "") begin : csr_updates
        `include "core_tile_tb_csr_updates.svh"
    end

    if (!PROGRAM && CASE == "") begin : counters
        `include "core_tile_tb_counters.svh"
    end

    if (!PROGRAM && CASE == "") begin : encodings
        `include "core_tile_tb_encodings.svh"
    end

    if (!PROGRAM && CASE == "") begin : directed
        initial begin
            wait (masked_wfi.done && traps.done && interrupts.done && csr_updates.done && counters.done && encodings.done);
            $display("PASS core_tile_tb: all directed cases");
            $finish;
        end

        initial begin
            #20ms;
            $fatal(1, "Directed cases did not finish");
        end
    end

    `include "core_tile_tb_masked_wfi.svh"

    if (!PROGRAM && CASE == "masked_wfi") begin : masked_wfi_only
        initial begin
            wait (masked_wfi.done);
            $display("PASS core_tile_tb CASE=masked_wfi");
            $finish;
        end
    end
endmodule
