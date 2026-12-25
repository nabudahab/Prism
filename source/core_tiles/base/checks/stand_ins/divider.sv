`ifndef DIVIDER
`define DIVIDER
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "divider_if.vh"

// Stand-in for Base's divider in riscv-formal builds. It follows the handshake
// of divider_if.vh with one held cycle per divide and none for reuse, and
// returns the operations that RISCV_FORMAL_ALTOPS gives DIV, DIVU, REM and
// REMU: the operand difference XORed with one constant per instruction. Reuse
// with other operands or another signedness than the last divide that was not a
// reuse inverts the result, so a wrong reuse request fails the check.
// divider_tb checks the arithmetic.
module divider (
    input logic clk,
    input logic n_rst,
    divider_if.div divif
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    word_t completed_a; // operands and signedness that a reuse must repeat
    word_t completed_b;
    logic completed_unsigned;
    divop_t captured_op;
    logic captured; // the requesting divide has been captured
    logic reused; // the captured divide is a reuse
    logic wrong_reuse;
    word_t difference;
    divop_t op;

    assign op = captured ? captured_op : divif.op;
    // The EX operands stay stable until consume, so they also serve a reuse.
    assign wrong_reuse = (captured ? reused : divif.reuse) &&
        (divif.operand_a != completed_a || divif.operand_b != completed_b || op[0] != completed_unsigned);
    assign difference = (divif.operand_a - divif.operand_b) ^ {32{wrong_reuse}};
    assign divif.hold = divif.request && !captured && !divif.reuse;
    assign divif.transfer_negate = 1'b0;

    always_comb begin
        case (op)
            DIV_SIGNED: begin
                divif.transfer_magnitude = difference ^ 32'h7f8529ec;
            end

            DIV_UNSIGNED: begin
                divif.transfer_magnitude = difference ^ 32'h10e8fd70;
            end

            REM_SIGNED: begin
                divif.transfer_magnitude = difference ^ 32'h8da68fa5;
            end

            default: begin // REM_UNSIGNED
                divif.transfer_magnitude = difference ^ 32'h3138d0e1;
            end
        endcase
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            captured <= 1'b0;
            reused <= 1'b0;
            captured_op <= DIV_SIGNED;
            completed_a <= '0;
            completed_b <= '0;
            completed_unsigned <= 1'b0;
        end
        else begin
            captured <= divif.request && !divif.consume;
            if (divif.request && !captured) begin
                captured_op <= divif.op;
                reused <= divif.reuse;
                if (!divif.reuse) begin
                    completed_a <= divif.operand_a;
                    completed_b <= divif.operand_b;
                    completed_unsigned <= divif.op[0];
                end
            end
        end
    end
endmodule
`endif
