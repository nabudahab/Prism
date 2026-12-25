`ifndef DIVIDER
`define DIVIDER
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "divider_if.vh"

// Stand-in for Base's divider in proofs. It follows the handshake of
// divider_if.vh: a divide holds EX for one cycle, a reuse for none. DIV, DIVU,
// REM and REMU return what RISCV_FORMAL_ALTOPS gives them, the operand
// difference XORed with one constant per instruction. The result is inverted,
// so the check fails, when the operands differ from those that the last divide
// other than a reuse captured, or when a reuse follows a divide that did not
// complete or had the other signedness. divider_tb checks the arithmetic.
module divider (
    input logic clk,
    input logic n_rst,
    divider_if.div divif
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    word_t captured_a; // operands and signedness of the last divide that was not a reuse
    word_t captured_b;
    logic captured_unsigned;
    logic completed; // that divide released hold before EX dropped its request
    divop_t captured_op;
    logic captured; // the requesting divide has been captured
    logic reused; // the captured divide is a reuse
    logic wrong; // the real unit would return another result
    word_t result;
    divop_t op;

    assign op = captured ? captured_op : divif.op;
    // Base holds the EX operands until consume, so they also show what was
    // captured. Comparing them costs the solver less than computing from the
    // captured copies.
    assign wrong = divif.operand_a != captured_a || divif.operand_b != captured_b ||
        ((captured ? reused : divif.reuse) && (!completed || op[0] != captured_unsigned));
    assign divif.hold = divif.request && !captured && !divif.reuse;
    // A signed divide of a negative dividend returns its result negated, so
    // the check fails unless MEM applies the sign.
    assign divif.transfer_negate = !op[0] && captured_a[WORD_W-1];
    assign divif.transfer_magnitude = divif.transfer_negate ? -result : result;

    always_comb begin
        result = (divif.operand_a - divif.operand_b) ^ {WORD_W{wrong}};
        case (op)
            DIV_SIGNED: begin
                result ^= 32'h7f8529ec;
            end

            DIV_UNSIGNED: begin
                result ^= 32'h10e8fd70;
            end

            REM_SIGNED: begin
                result ^= 32'h8da68fa5;
            end

            default: begin // REM_UNSIGNED
                result ^= 32'h3138d0e1;
            end
        endcase
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            captured <= 1'b0;
            reused <= 1'b0;
            captured_op <= DIV_SIGNED;
            captured_a <= '0;
            captured_b <= '0;
            captured_unsigned <= 1'b0;
            completed <= 1'b0;
        end
        else begin
            captured <= divif.request && !divif.consume;
            if (divif.request && !captured) begin
                captured_op <= divif.op;
                reused <= divif.reuse;
                if (!divif.reuse) begin
                    captured_a <= divif.operand_a;
                    captured_b <= divif.operand_b;
                    captured_unsigned <= divif.op[0];
                    completed <= 1'b0;
                end
            end
            else if (divif.request && !reused) begin
                completed <= 1'b1;
            end
        end
    end
endmodule
`endif
