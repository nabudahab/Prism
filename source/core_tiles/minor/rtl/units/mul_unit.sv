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
    parameter bit BYPASS = core_uarch_pkg::LOAD_USE_BYPASS != 0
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
        .BYPASS(BYPASS)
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
        .pop(fire),
        .head_valid(),
        .head_ready(head_ready),
        .head_payload(operation),
        .head_values(operands)
    );

    assign fire = head_ready;

    // Operands extended to 33 bits with the operation's signedness; the
    // signed 66-bit product then holds every variant's high word.
    logic signed [32:0] multiplicand;
    logic signed [32:0] multiplier;
    logic signed [49:0] low_partial; // multiplicand * multiplier[15:0]
    logic signed [49:0] high_partial; // multiplicand * multiplier[32:16]

    always_comb begin
        multiplicand = {(operation.op == MUL_HIGH_SS || operation.op == MUL_HIGH_SU) &&
            operands[0][31], operands[0]};
        multiplier = {operation.op == MUL_HIGH_SS && operands[1][31], operands[1]};
        low_partial = multiplicand * $signed({1'b0, multiplier[15:0]});
        high_partial = multiplicand * $signed(multiplier[32:16]);
    end

    function automatic word_t select_word(input mulop_t op, input logic signed [65:0] product);
        return op == MUL_LOW ? product[31:0] : product[63:32];
    endfunction

    function automatic logic signed [65:0] sum_partials(input logic signed [49:0] low,
            input logic signed [49:0] high);
        return 66'(low) + (66'(high) <<< 16);
    endfunction

    if (BUILT_STAGES == 1) begin : one_stage
        always_comb begin
            result.valid = fire;
            result.tag = operation.tag;
            result.value = select_word(operation.op, sum_partials(low_partial, high_partial));
        end
    end
    else begin : registered_stages
        logic partial_valid;
        tag_t partial_tag;
        mulop_t partial_op;
        logic signed [49:0] partial_low;
        logic signed [49:0] partial_high;
        logic signed [65:0] partial_sum;

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                partial_valid <= 1'b0;
                partial_tag <= '0;
                partial_op <= MUL_LOW;
                partial_low <= '0;
                partial_high <= '0;
            end
            else begin
                partial_valid <= fire && !flush;
                partial_tag <= operation.tag;
                partial_op <= operation.op;
                partial_low <= low_partial;
                partial_high <= high_partial;
            end
        end

        assign partial_sum = sum_partials(partial_low, partial_high);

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
