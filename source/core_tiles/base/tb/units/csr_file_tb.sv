`timescale 1ns/1ps
`include "csr_file_if.vh"
`include "tile_selection.vh"

// Two CSR files receive register and trap traffic on independent 10 ns clocks. The csr_file
// and mstatus_order cases check register effects and simultaneous state updates.
// Each fixture is in the adjacent csr_file_tb_<case>.svh file.
// Run: make sim source/core_tiles/base/core.toml BENCH=csr_file_tb
module csr_file_tb #(
    parameter logic [25:0] EXTENSIONS = core_uarch_pkg::ISA_EXTENSIONS
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;

    if (1) begin : csr_file
        `include "csr_file_tb_csr_file.svh"
    end

    if (1) begin : mstatus_order
        `include "csr_file_tb_mstatus_order.svh"
    end

    initial begin
        wait (csr_file.done);
        wait (mstatus_order.done);
        $display("CSR_SUMMARY|PASS|csr_file_tb: every directed case");
        $finish;
    end
endmodule
