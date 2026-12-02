`timescale 1ns/1ps
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "control_if.vh"
`include "datapath_packets_pkg.vh"
`include "trap_causes_pkg.vh"

// The Base control decoder receives legal and malformed instructions. The control,
// control_exception, register_operands and source_use fixtures check decode controls,
// exceptions and register dependencies.
// Each fixture is in the adjacent control_tb_<case>.svh file.
// Run: make sim source/core_tiles/base/core.toml BENCH=control_tb
module control_tb #(
    parameter logic [25:0] EXTENSIONS = core_uarch_pkg::ISA_EXTENSIONS
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    if (1) begin : control
        `include "control_tb_control.svh"
    end

    if (1) begin : control_exception
        `include "control_tb_control_exception.svh"
    end

    if (1) begin : register_operands
        `include "control_tb_register_operands.svh"
    end

    if (1) begin : source_use
        `include "control_tb_source_use.svh"
    end

    initial begin
        wait (control.done);
        wait (control_exception.done);
        wait (register_operands.done);
        wait (source_use.done);
        $display("PASS: control_tb: every directed case");
        $finish;
    end
endmodule
