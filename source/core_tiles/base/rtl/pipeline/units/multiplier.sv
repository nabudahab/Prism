`ifndef MULTIPLIER
`define MULTIPLIER
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "multiplier_if.vh"

// Two-stage RV32 Zmmul multiplier (multiplier_if.vh). EX forms the full 64-bit
// product, which is captured at the EX/MEM edge; MEM selects the requested half.
//
// Each operand is extended to 33 bits with its sign when signed and zero
// otherwise, so one signed 33x33 multiply serves MUL, MULH, MULHSU and MULHU.
// On 7-series parts synthesis builds it from four DSP48E1 slices whose cascade
// adders sum the partial products inside EX, and absorbs the capture register
// into the last slice's output register. Keep the product as one expression
// and the register directly after it: an explicit partial-product split summed
// in MEM moves that sum into fabric adders and costs about 10% of routed Base
// frequency in a multiply-only build.
// clk is the only clock; there is no reset (see the interface).
module multiplier (
    input logic clk,
    multiplier_if.mul mulif
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    logic a_signed;
    logic b_signed;
    logic signed [65:0] full_product;

    // MULH treats both operands as signed, MULHSU only rs1; MUL's low word is
    // the same for every signedness.
    assign a_signed = mulif.op inside {MUL_HIGH_SS, MUL_HIGH_SU};
    assign b_signed = mulif.op == MUL_HIGH_SS;
    assign full_product = $signed({a_signed & mulif.operand_a[31], mulif.operand_a}) *
        $signed({b_signed & mulif.operand_b[31], mulif.operand_b});

    // Captured product and half selection (MEM-side state).
    logic [63:0] product;
    logic high_half;

    always_ff @(posedge clk) begin
        if (mulif.load_enable) begin
            product <= full_product[63:0];
            high_half <= mulif.op != MUL_LOW;
        end
    end

    assign mulif.result = high_half ? product[63:32] : product[31:0];
endmodule
`endif
