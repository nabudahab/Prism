`include "coherent_bus_if.vh"
`timescale 1ns/1ps
`include "tile_selection.vh"
`include "memory_map_pkg.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`ifdef PRISM_HAS_DCACHE
`include "dcache_uarch_pkg.vh"
`endif

// Singlecycle core_tile with a delayed-memory program harness and independent directed
// fixtures. Each directed fixture drives its own 10 ns clock and active-low reset. The
// compressed_fetch and masked_wfi cases are shared tile contract fixtures in
// source/contracts/interfaces.
// PROGRAM selects the RAM-image harness. Directed case files beside this bench use
// core_tile_tb_<case>.svh. They cover atomics, cache_faults, fence, interrupts, memory,
// memory_rate, rate.
// Run: make sim verification/configs/singlecycle.toml BENCH=core_tile_tb CASE=directed
module core_tile_tb #(
    parameter bit PROGRAM = 0,
    parameter string CASE = ""
);
    if (PROGRAM) begin : program_case
        `include "core_tile_tb_program.svh"
    end
    else if (CASE == "") begin : directed
        if (1) begin : interrupts
            `include "core_tile_tb_interrupts.svh"
        end

        if (1) begin : rate
            `include "core_tile_tb_rate.svh"
        end

        if (1) begin : memory
            `include "core_tile_tb_memory.svh"
        end

        if (1) begin : memory_rate
            `include "core_tile_tb_memory_rate.svh"
        end

        if (1) begin : fence
            `include "core_tile_tb_fence.svh"
        end

        if (1) begin : cache_faults
            `include "core_tile_tb_cache_faults.svh"
        end

        if (1) begin : atomics
            `include "core_tile_tb_atomics.svh"
        end

        if (core_uarch_pkg::C_EXTENSION) begin : compressed_fetch
            `include "core_tile_tb_compressed_fetch.svh"
        end
        else begin : compressed_fetch
            bit done = 1;
        end

        initial begin
            wait (core_tile_tb.masked_wfi.done);
            wait (interrupts.done && rate.done && memory.done && memory_rate.done && fence.done && cache_faults.done && atomics.done &&
                compressed_fetch.done);
            $display("PASS core_tile_tb: all directed cases");
            $finish;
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
