`ifndef MUL_UNIT_SV
`define MUL_UNIT_SV
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"
`include "operand_queue.sv"

// One multiplier functional unit's datapath (MUL, MULH, MULHSU, MULHU).
// OP_LAT and SRC_LAT are the unit's gem5 opLat and source latency (the
// package's MUL_OP_LAT and MUL_SRC_LAT); STAGES = OP_LAT - max(SRC_LAT, 1)
// cycles remain for the multiplication. Issued operations wait in an operand
// queue of OP_LAT entries and fire oldest first, one per cycle, once both
// operands are captured, or with BYPASS in the cycle load_result carries
// the last missing one. A fired operation spends BUILT_STAGES =
// min(STAGES, 3) cycles in the multiplier and drives result
// combinationally in the last of them:
//   1: the full 33x33-bit product in the firing cycle;
//   2: partial products registered, then sum and selection;
//   3: partial products, sum, then selection, each registered.
// The unit's fu_pipeline in execute decides when the operation may commit;
// STAGES >= 1 makes the result registered before that cycle.
//
// flush (stream change) drops waiting and multiplying operations.
// clk rising edge; n_rst asynchronous, active low.
module mul_unit #(
    parameter int OP_LAT = core_uarch_pkg::MUL_OP_LAT,
    parameter int SRC_LAT = core_uarch_pkg::MUL_SRC_LAT,
    parameter bit BYPASS = core_uarch_pkg::LOAD_USE_BYPASS != 0,
    parameter bit STAGED_BUSES = 1'b0
) (
    input logic clk,
    input logic n_rst,
    input logic flush,
    input logic push,
    input execute_pkg::mul_operation_t push_operation,
    input execute_pkg::operand_t [1:0] push_operands, // rs1, rs2
    input pipeline_pkg::result_t [execute_pkg::BUS_COUNT-1:0] buses,
    input pipeline_pkg::result_t load_result, // memory_result, the load data bus; read only with BYPASS
    output pipeline_pkg::result_t result
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int STAGES = OP_LAT - (SRC_LAT > 1 ? SRC_LAT : 1);
    localparam int BUILT_STAGES = STAGES > 3 ? 3 : STAGES;

    if (!(in_range(OP_LAT, 1, SIZE_MOST) && in_range(SRC_LAT, 0, SIZE_MOST))) begin : illegal_mul_range
        $fatal(1, "MUL_OP_LAT (%0d) must be from 1 to %0d and MUL_SRC_LAT (%0d) from 0 to %0d", OP_LAT, SIZE_MOST, SRC_LAT,
            SIZE_MOST);
    end

    if (STAGES < 1) begin : illegal_mul_latency
        $fatal(1, "MUL_OP_LAT (%0d) must be at least max(MUL_SRC_LAT (%0d), 1) + 1", OP_LAT, SRC_LAT);
    end

    logic head_ready;
    mul_operation_t operation;
    word_t [1:0] operands;
    logic fire;

    operand_queue #(
        .DEPTH(OP_LAT),
        .payload_t(mul_operation_t),
        .BYPASS(BYPASS),
        .STAGED_BUSES(STAGED_BUSES)
    ) waiting (
        .clk(clk),
        .n_rst(n_rst),
        .flush(flush),
        .push(push),
        .push_payload(push_operation),
        .push_operands(push_operands),
        .push_offset('0),
        .buses(buses),
        .bypass(load_result),
        .bypass_cache_valid(1'b0),
        .bypass_cache_live(1'b0),
        .bypass_cache_tag('0),
        .bypass_cache_value('0),
        .bypass_owed_value('0),
        .bypass_owed_valid(1'b0),
        .bypass_owed_tag('0),
        .pop(fire),
        .head_valid(),
        .head_ready(head_ready),
        .head_payload(operation),
        .head_values(operands),
        .head_non_cache_values(),
        .head_use_cache_bypass()
    );

    assign fire = head_ready;

    // Operands extended to 33 bits with the operation's signedness and split
    // into 17-bit halves (unsigned low + signed high) so each partial product
    // fits one 25x18 DSP block with no combinational PCIN cascade.
    logic signed [32:0] multiplicand;
    logic signed [32:0] multiplier;
    logic signed [16:0] a_lo;
    logic signed [16:0] a_hi;
    logic signed [16:0] b_lo;
    logic signed [16:0] b_hi;
    logic signed [33:0] prod_ll;
    logic signed [33:0] prod_lh;
    logic signed [33:0] prod_hl;
    logic signed [33:0] prod_hh;

    always_comb begin
        multiplicand = {(operation.op == MUL_HIGH_SS || operation.op == MUL_HIGH_SU) &&
            operands[0][31], operands[0]};
        multiplier = {operation.op == MUL_HIGH_SS && operands[1][31], operands[1]};
        a_lo = $signed({1'b0, multiplicand[15:0]});
        a_hi = $signed(multiplicand[32:16]);
        b_lo = $signed({1'b0, multiplier[15:0]});
        b_hi = $signed(multiplier[32:16]);
        prod_ll = a_lo * b_lo;
        prod_lh = a_lo * b_hi;
        prod_hl = a_hi * b_lo;
        prod_hh = a_hi * b_hi;
    end

    function automatic word_t select_word(input mulop_t op, input logic signed [65:0] product);
        return op == MUL_LOW ? product[31:0] : product[63:32];
    endfunction

    function automatic logic signed [65:0] sum_quad(
        input logic signed [33:0] ll,
        input logic signed [33:0] lh,
        input logic signed [33:0] hl,
        input logic signed [33:0] hh
    );
        logic signed [34:0] mid_sum;

        mid_sum = 35'(lh) + 35'(hl);
        return 66'(ll) + (66'(mid_sum) <<< 16) + (66'(hh) <<< 32);
    endfunction

    if (BUILT_STAGES == 1) begin : one_stage
        always_comb begin
            result.valid = fire;
            result.tag = operation.tag;
            result.value = select_word(operation.op, sum_quad(prod_ll, prod_lh, prod_hl, prod_hh));
        end
    end
    else begin : registered_stages
        logic partial_valid;
        (* max_fanout = 24 *) tag_t partial_tag;
        mulop_t partial_op;
        logic signed [33:0] partial_ll;
        logic signed [33:0] partial_lh;
        logic signed [33:0] partial_hl;
        logic signed [33:0] partial_hh;
        logic signed [65:0] partial_sum;

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                partial_valid <= 1'b0;
                partial_tag <= '0;
                partial_op <= MUL_LOW;
            end
            else begin
                partial_valid <= fire && !flush;
                partial_tag <= operation.tag;
                partial_op <= operation.op;
            end
        end

        // No async reset on the four partial-product registers so synthesis
        // packs each directly into its DSP48E1 P register.
        always_ff @(posedge clk) begin
            partial_ll <= prod_ll;
            partial_lh <= prod_lh;
            partial_hl <= prod_hl;
            partial_hh <= prod_hh;
        end

        assign partial_sum = sum_quad(partial_ll, partial_lh, partial_hl, partial_hh);

        if (BUILT_STAGES == 2) begin : sum_and_select
            always_comb begin
                result.valid = partial_valid;
                result.tag = partial_tag;
                result.value = select_word(partial_op, partial_sum);
            end
        end
        else begin : sum_then_select
            logic sum_valid;
            tag_t sum_tag;
            mulop_t sum_op;
            logic signed [65:0] sum;

            always_ff @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    sum_valid <= 1'b0;
                    sum_tag <= '0;
                    sum_op <= MUL_LOW;
                    sum <= '0;
                end
                else begin
                    sum_valid <= partial_valid && !flush;
                    sum_tag <= partial_tag;
                    sum_op <= partial_op;
                    sum <= partial_sum;
                end
            end

            always_comb begin
                result.valid = sum_valid;
                result.tag = sum_tag;
                result.value = select_word(sum_op, sum);
            end
        end
    end
endmodule
`endif // MUL_UNIT_SV
