`include "coherent_bus_if.vh"
`timescale 1ns/1ps
`include "tile_selection.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`ifdef PRISM_HAS_DCACHE
`include "dcache_uarch_pkg.vh"
`endif
`include "directed_env.sv"

// Minor core_tile with a delayed-memory program harness and independent directed
// fixtures. Each directed fixture drives its own 10 ns clock and active-low reset.
// The compressed_fetch and masked_wfi cases are shared tile contract fixtures in
// source/contracts/interfaces.
// The device_interrupt, dual_retirement, interrupt_enable, fence and
// terminal_fetch cases are directed_env.sv instances (USE_TILE = 1), each running its
// core_tile_tb_<case>.svh program and checking every retirement stream
// against a sequential model.
// PROGRAM selects the RAM-image harness (verification_env.sv).
// Run: make sim configs/minor.toml BENCH=core_tile_tb CASE=directed
module core_tile_tb #(
    parameter bit PROGRAM = 0,
    parameter string CASE = ""
);
    if (PROGRAM) begin : program_case
        `include "core_tile_tb_program.svh"
    end
    else if (CASE == "") begin : directed
        if (core_uarch_pkg::C_EXTENSION) begin : compressed_fetch
            `include "core_tile_tb_compressed_fetch.svh"
        end
        else begin : compressed_fetch
            bit done = 1'b1;
        end

        directed_env #(.CASE("device_interrupt")) device_interrupt();
        directed_env #(.CASE("dual_retirement")) dual_retirement();
        directed_env #(.CASE("interrupt_enable")) interrupt_enable();
        directed_env #(.CASE("fence")) fence();
        directed_env #(.CASE("terminal_fetch")) terminal_fetch();

        initial begin
            wait (core_tile_tb.masked_wfi.done);
            wait (compressed_fetch.done);
            wait (device_interrupt.done);
            wait (dual_retirement.done);
            wait (interrupt_enable.done);
            wait (fence.done);
            wait (terminal_fetch.done);
            $display("PASS core_tile_tb: every directed case");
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
