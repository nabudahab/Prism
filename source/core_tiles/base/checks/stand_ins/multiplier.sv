`ifndef MULTIPLIER
`define MULTIPLIER
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "multiplier_if.vh"

// Stand-in for Base's multiplier in riscv-formal builds. It keeps the timing of
// multiplier_if.vh and returns the operations that RISCV_FORMAL_ALTOPS gives
// MUL, MULH, MULHSU and MULHU: a sum or difference XORed with one constant per
// instruction. A solver can then prove operand selection, stalls and
// writeback; multiplier_tb checks the arithmetic.
module multiplier (
    input logic clk,
    multiplier_if.mul mulif
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    word_t alternative;

    always_comb begin
        case (mulif.op)
            MUL_LOW: begin
                alternative = (mulif.operand_a + mulif.operand_b) ^ 32'h5876063e;
            end

            MUL_HIGH_SS: begin
                alternative = (mulif.operand_a + mulif.operand_b) ^ 32'hf6583fb7;
            end

            MUL_HIGH_SU: begin
                alternative = (mulif.operand_a - mulif.operand_b) ^ 32'hecfbe137;
            end

            default: begin // MUL_HIGH_UU
                alternative = (mulif.operand_a + mulif.operand_b) ^ 32'h949ce5e8;
            end
        endcase
    end

    always_ff @(posedge clk) begin
        if (mulif.load_enable) begin
            mulif.result <= alternative;
        end
    end
endmodule
`endif
