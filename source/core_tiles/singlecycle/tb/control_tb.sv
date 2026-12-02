`timescale 1ns/1ps
`include "core_uarch_pkg.vh"
`include "control_if.vh"

// Singlecycle decoder under the selected core_uarch_pkg profile. Substitutes
// every index 0-31 into each operand field of the register-using formats;
// under E, x16-x31 operands decode as illegal. FENCE and FENCE.I ignore their
// unused fields. Without C, every encoding whose low two bits are not 11
// decodes as illegal.
// atomics: every funct5 and funct3 of opcode 0x2f with each aq/rl setting.
// With A, LR.W, SC.W and the nine AMOs decode with their access and AMO
// operation, LR.W requires rs2 = x0 and the E operand rule applies; without
// A, every encoding is illegal.
// Case files beside this bench use control_tb_<case>.svh.
// Cases: register_operands, atomics.
// Run: make sim verification/configs/singlecycle.toml BENCH=control_tb.sv
module control_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import control_types_pkg::*;
    `include "control_tb_register_operands.svh"

    if (1) begin : atomics
        `include "control_tb_atomics.svh"
    end
endmodule
