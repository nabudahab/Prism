`include "coherent_bus_if.vh"
`timescale 1ns/1ps
`include "tile_selection.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`ifdef PRISM_HAS_ICACHE
`include "icache_uarch_pkg.vh"
`endif
`ifdef PRISM_HAS_DCACHE
`include "dcache_uarch_pkg.vh"
`endif
`include "memory_map_pkg.vh"
`include "mmio_if.vh"
`include "timer.sv"
`include "coherence_pkg.vh"

// Base core_tile with a delayed-memory program harness and independent directed fixtures.
// Each directed fixture drives its own 10 ns clock and active-low reset. The
// compressed_fetch and masked_wfi cases are shared tile contract fixtures in
// source/contracts/interfaces.
// PROGRAM selects the RAM-image harness. Directed case files beside this bench use
// core_tile_tb_<case>.svh. They cover data_access, fence_i, memory_fault,
// timer_interrupt, wfi_cache.
// Run: make sim source/core_tiles/base/core.toml BENCH=core_tile_tb CASE=directed
module core_tile_tb #(
    parameter bit PROGRAM = 0,
    parameter string CASE = "",
    parameter logic [25:0] EXTENSIONS = core_uarch_pkg::ISA_EXTENSIONS
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import memory_map_pkg::*;

    if (PROGRAM) begin : program_case
        `include "core_tile_tb_program.svh"
    end
    else if (CASE == "") begin : directed
        if (1) begin : fence_i
            `include "core_tile_tb_fence_i.svh"
        end

        if (1) begin : data_access
            `include "core_tile_tb_data_access.svh"
        end

        if (1) begin : memory_fault
            `include "core_tile_tb_memory_fault.svh"
        end

        for (genvar case_index = 0; case_index < 2; case_index++) begin : timer_interrupt
            `include "core_tile_tb_timer_interrupt.svh"
        end

        for (genvar case_index = 0; case_index < 2; case_index++) begin : wfi_cache
            `include "core_tile_tb_wfi_cache.svh"
        end

        if (C_EXTENSION) begin : compressed_fetch
            `include "core_tile_tb_compressed_fetch.svh"
        end
        else begin : compressed_fetch
            bit done = 1'b1;
        end

        initial begin
            wait (core_tile_tb.masked_wfi.done);
            wait (compressed_fetch.done);
            wait (data_access.done);
            wait (fence_i.done);
            wait (memory_fault.done);
            wait (timer_interrupt[0].done);
            wait (timer_interrupt[1].done);
            wait (wfi_cache[0].done);
            wait (wfi_cache[1].done);
            $display("PASS: core_tile_tb: every directed case");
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
