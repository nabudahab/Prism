`ifndef INT_UNIT_SV
`define INT_UNIT_SV
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"
`include "operand_queue.sv"

// One integer functional unit's datapath: ALU operations, conditional
// branches, JAL and JALR. Issued operations wait in an operand queue of
// INT_OP_LAT entries and fire oldest first once both operands are captured,
// or with BYPASS in the cycle load_result carries the last missing one.
// While the oldest waits for a load that is not delivering, the next one with
// both operands fires, so work behind a missed load is done when it returns;
// the result and the branch outcome are combinational in the firing cycle,
// on result and outcome, and execute registers them into the completion
// buffer. The unit's fu_pipeline in execute decides when the operation may
// commit; this unit only has to finish before then, which INT_OP_LAT >=
// max(INT_SRC_LAT, 1) + 1 guarantees for operands that arrive on time.
//
// flush (stream change) drops every waiting operation; an operation firing
// in the flush cycle still drives its result, which belongs to a wrong-path
// in-flight entry.
// clk rising edge; n_rst asynchronous, active low.
module int_unit #(
    parameter bit BYPASS = core_uarch_pkg::LOAD_USE_BYPASS != 0,
    parameter bit STAGED_BUSES = 1'b0,
    parameter bit SPLIT_BYPASS = 1'b0
) (
    input logic clk,
    input logic n_rst,
    input logic flush,
    input logic push,
    input execute_pkg::int_operation_t push_operation,
    input execute_pkg::operand_t [1:0] push_operands, // rs1, rs2
    input pipeline_pkg::result_t [execute_pkg::BUS_COUNT-1:0] buses,
    input pipeline_pkg::result_t load_result, // memory_result, the load data bus; read only with BYPASS
    input logic bypass_cache_valid,
    input logic bypass_cache_live,
    input pipeline_pkg::tag_t bypass_cache_tag,
    input riscv_pkg::word_t bypass_cache_value,
    input riscv_pkg::word_t bypass_owed_value,
    input logic bypass_owed_valid,
    input pipeline_pkg::tag_t bypass_owed_tag,
    output pipeline_pkg::result_t result, // rd value: ALU result or link address
    output execute_pkg::branch_outcome_t outcome, // valid with result
    output logic outcome_has_branch, // outcome.reason != BRANCH_NONE, parallel with outcome
    output logic outcome_changes // branch_changes_stream(outcome.reason), parallel with outcome
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    if (INT_STAGES < 1) begin : illegal_int_latency
        $fatal(1, "INT_OP_LAT (%0d) must be at least max(INT_SRC_LAT (%0d), 1) + 1", INT_OP_LAT, INT_SRC_LAT);
    end

    logic head_valid;
    logic head_ready;
    int_operation_t operation;
    word_t [1:0] operands;
    word_t [1:0] non_cache_operands;
    logic [1:0] use_cache_bypass;
    (* max_fanout = 24 *) logic fire;

    operand_queue #(
        .DEPTH(INT_OP_LAT),
        .payload_t(int_operation_t),
        .BYPASS(BYPASS),
        .STAGED_BUSES(STAGED_BUSES),
        .SPLIT_BYPASS(SPLIT_BYPASS),
        .OVERTAKE(BYPASS && STAGED_BUSES)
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
        .bypass_cache_valid(bypass_cache_valid),
        .bypass_cache_live(bypass_cache_live),
        .bypass_cache_tag(bypass_cache_tag),
        .bypass_cache_value(bypass_cache_value),
        .bypass_owed_value(bypass_owed_value),
        .bypass_owed_valid(bypass_owed_valid),
        .bypass_owed_tag(bypass_owed_tag),
        .pop(fire),
        .head_valid(head_valid),
        .head_ready(head_ready),
        .head_payload(operation),
        .head_values(operands),
        .head_non_cache_values(non_cache_operands),
        .head_use_cache_bypass(use_cache_bypass)
    );

    assign fire = head_ready;

    // Carry-save equality test: (a + b) == k without propagating a carry chain.
    // Balanced 2-level 6-input reduction keeps jalr_matches to 3 LUT levels.
    function automatic logic sum_is(input word_t a, input word_t b, input word_t k);
        word_t sum_bits;
        word_t carry_bits;
        word_t eq_bits;
        logic [5:0] grp;

        sum_bits = a ^ b ^ ~k;
        carry_bits = ((a & b) | ((a ^ b) & ~k)) << 1;
        eq_bits = sum_bits ^ carry_bits;
        grp[0] = &eq_bits[5:0];
        grp[1] = &eq_bits[11:6];
        grp[2] = &eq_bits[17:12];
        grp[3] = &eq_bits[23:18];
        grp[4] = &eq_bits[29:24];
        grp[5] = &eq_bits[31:30];
        return &grp;
    endfunction

    // Whether ((a + b) & ~1) == k: bit 0 of k must be zero, and the carry out
    // of bit 0 feeds bits [31:1].
    function automatic logic jalr_matches(input word_t a, input word_t b, input word_t k);
        logic carry0;

        carry0 = a[0] & b[0];
        return !k[0] && sum_is({a[31:1], carry0}, {b[31:1], carry0}, {k[31:1], 1'b0});
    endfunction

    word_t rs1;
    word_t rs2;
    word_t port_a;
    word_t port_b;
    logic is_sub;
    logic is_signed_cmp;
    logic [32:0] ext_a;
    logic [32:0] ext_b;
    logic [33:0] addsub_res;
    logic cmp_lt;
    logic cmp_eq;
    (* max_fanout = 16 *) logic [4:0] shamt;
    word_t shift_out;
    word_t alu_out;
    word_t link;
    word_t pc_target;
    logic target_is_link;
    logic target_matches_pred;
    logic jalr_is_link;
    logic jalr_matches_pred;
    assign rs1 = operands[0];
    assign rs2 = operands[1];

    // Branches compare both registers and JALR adds its immediate to rs1.
    // Share the input selection with logic and shifts. Live cache data enters
    // at the last mux before the adder.
    always_comb begin
        logic branch_op;
        logic jalr_op;
        logic a_is_pc;
        logic a_is_zero;
        logic b_is_imm;
        word_t port_a_nocache;
        word_t port_b_nocache;
        logic port_a_takes_cache;
        logic port_b_takes_cache;

        branch_op = operation.kind == KIND_BRANCH;
        jalr_op = operation.kind == KIND_JALR;
        a_is_pc = !branch_op && !jalr_op && operation.alu_a == A_PC;
        a_is_zero = !branch_op && !jalr_op && operation.alu_a == A_ZERO;
        b_is_imm = jalr_op || (!branch_op && operation.alu_b_imm);
        port_a_nocache = a_is_pc ? operation.pc : (a_is_zero ? '0 : non_cache_operands[0]);
        port_b_nocache = b_is_imm ? operation.imm : non_cache_operands[1];
        port_a_takes_cache = use_cache_bypass[0] && !a_is_pc && !a_is_zero;
        port_b_takes_cache = use_cache_bypass[1] && !b_is_imm;
        port_a = port_a_takes_cache ? bypass_cache_value : port_a_nocache;
        port_b = port_b_takes_cache ? bypass_cache_value : port_b_nocache;
        is_sub = branch_op || (!jalr_op && (operation.alu_op == ALU_SUB ||
            operation.alu_op == ALU_SLT || operation.alu_op == ALU_SLTU));
        is_signed_cmp = branch_op ?
            (operation.condition == CONDITION_LT || operation.condition == CONDITION_GE) :
            (operation.alu_op == ALU_SLT);
        ext_a = {is_signed_cmp && port_a[31], port_a};
        ext_b = {is_signed_cmp && port_b[31], port_b};
        addsub_res = {1'b0, ext_a} + {1'b0, is_sub ? ~ext_b : ext_b} + 34'(is_sub);
        cmp_lt = addsub_res[32];
        cmp_eq = rs1 == rs2;
    end

    // Reversing the input and output turns the right shifter into SLL.
    // The extra sign bit selects zero fill or sign extension for right shifts.
    assign shamt = port_b[4:0];

    always_comb begin
        logic left;
        logic fill;
        word_t shift_input;
        word_t shifted;

        left = operation.alu_op == ALU_SLL;
        fill = operation.alu_op == ALU_SRA && port_a[31];
        for (int i = 0; i < 32; i++) begin
            shift_input[i] = left ? port_a[31-i] : port_a[i];
        end
        shifted = word_t'($signed({fill, shift_input}) >>> shamt);
        for (int i = 0; i < 32; i++) begin
            shift_out[i] = left ? shifted[31-i] : shifted[i];
        end
    end

    always_comb begin
        logic is_jump;
        logic is_addsub;
        logic is_shift;
        word_t fast_other_out;

        is_jump = operation.kind == KIND_JAL || operation.kind == KIND_JALR;
        is_addsub = !is_jump && (operation.alu_op == ALU_ADD || operation.alu_op == ALU_SUB);
        is_shift = !is_jump &&
            (operation.alu_op == ALU_SLL || operation.alu_op == ALU_SRL || operation.alu_op == ALU_SRA);
        if (is_jump) begin
            fast_other_out = link;
        end
        else begin
            case (operation.alu_op)
                ALU_SLT, ALU_SLTU: begin
                    fast_other_out = {31'b0, cmp_lt};
                end

                ALU_AND: begin
                    fast_other_out = port_a & port_b;
                end

                ALU_OR: begin
                    fast_other_out = port_a | port_b;
                end

                ALU_XOR: begin
                    fast_other_out = port_a ^ port_b;
                end

                default: begin
                    fast_other_out = '0;
                end
            endcase
        end
        alu_out = is_shift ? shift_out : (is_addsub ? addsub_res[31:0] : fast_other_out);
    end

    assign link = sequential_pc(operation.pc, operation.compressed);
    assign pc_target = operation.pc + operation.imm;
    assign target_is_link = pc_target == link;
    assign target_matches_pred = pc_target == operation.predicted_target;
    assign jalr_is_link = jalr_matches(rs1, operation.imm, link);
    assign jalr_matches_pred = jalr_matches(rs1, operation.imm, operation.predicted_target);

    // Precompute conditional branch outcomes so branch_taken_sel enters
    // branch_outcome through one 2:1 mux, while JALR exits directly without
    // passing through the branch mux.
    branch_outcome_t branch_outcome_true;
    branch_outcome_t branch_outcome_false;
    branch_outcome_t branch_outcome;
    branch_outcome_t jalr_outcome;
    logic is_eq_branch;
    (* max_fanout = 16 *) logic branch_taken_sel;

    function automatic branch_reason_t resolve_reason(
        input logic predicted_taken,
        input logic taken,
        input logic matches_pred
    );
        if (predicted_taken) begin
            if (!taken) begin
                return BRANCH_BAD_PREDICTION;
            end
            else if (matches_pred) begin
                return BRANCH_CORRECT;
            end
            else begin
                return BRANCH_BAD_TARGET;
            end
        end
        else if (taken) begin
            return BRANCH_UNPREDICTED;
        end
        else begin
            return BRANCH_NONE;
        end
    endfunction

    always_comb begin
        logic true_taken;
        logic jalr_taken;

        true_taken = !target_is_link;
        jalr_taken = !jalr_is_link;

        branch_outcome_true.next_pc = pc_target;
        branch_outcome_true.taken = true_taken;
        branch_outcome_true.reason = resolve_reason(operation.predicted_taken, true_taken, target_matches_pred);

        branch_outcome_false.next_pc = link;
        branch_outcome_false.taken = 1'b0;
        branch_outcome_false.reason = resolve_reason(operation.predicted_taken, 1'b0, target_matches_pred);

        jalr_outcome.next_pc = {addsub_res[31:1], 1'b0};
        jalr_outcome.taken = jalr_taken;
        jalr_outcome.reason = resolve_reason(operation.predicted_taken, jalr_taken, jalr_matches_pred);

        result.valid = fire;
        result.tag = operation.tag;
        result.value = alu_out;

        is_eq_branch = operation.condition == CONDITION_EQ || operation.condition == CONDITION_NE;
        branch_taken_sel = cmp_eq ^ operation.condition[0];
        branch_outcome = branch_taken_sel ? branch_outcome_true : branch_outcome_false;

        begin : select_outcome
            logic branch_uses_lt;
            branch_outcome_t branch_lt_true;
            branch_outcome_t branch_lt_false;
            branch_outcome_t non_lt_outcome;
            logic lt_true_hb;
            logic lt_false_hb;
            logic non_lt_hb;
            logic lt_true_ch;
            logic lt_false_ch;
            logic non_lt_ch;

            branch_uses_lt = operation.kind == KIND_BRANCH && !is_eq_branch;
            branch_lt_true = operation.condition[0] ? branch_outcome_false : branch_outcome_true;
            branch_lt_false = operation.condition[0] ? branch_outcome_true : branch_outcome_false;
            case (operation.kind)
                KIND_BRANCH: begin
                    non_lt_outcome = branch_outcome;
                end

                KIND_JAL: begin
                    non_lt_outcome = branch_outcome_true;
                end

                KIND_JALR: begin
                    non_lt_outcome = jalr_outcome;
                end

                default: begin
                    non_lt_outcome = branch_outcome_false;
                end
            endcase
            // Late cmp_lt (addsub_res[32]) selects outcome through one LUT5.
            outcome = branch_uses_lt ? (cmp_lt ? branch_lt_true : branch_lt_false) : non_lt_outcome;
            lt_true_hb = branch_lt_true.reason != BRANCH_NONE;
            lt_false_hb = branch_lt_false.reason != BRANCH_NONE;
            non_lt_hb = non_lt_outcome.reason != BRANCH_NONE;
            lt_true_ch = branch_changes_stream(branch_lt_true.reason);
            lt_false_ch = branch_changes_stream(branch_lt_false.reason);
            non_lt_ch = branch_changes_stream(non_lt_outcome.reason);
            outcome_has_branch = branch_uses_lt ? (cmp_lt ? lt_true_hb : lt_false_hb) : non_lt_hb;
            outcome_changes = branch_uses_lt ? (cmp_lt ? lt_true_ch : lt_false_ch) : non_lt_ch;
        end
    end

`ifndef SYNTHESIS
    always @(posedge clk or negedge n_rst) begin
        if (n_rst && fire) begin
            if (outcome_has_branch !== (outcome.reason != BRANCH_NONE) ||
                    outcome_changes !== branch_changes_stream(outcome.reason)) begin
                $fatal(1, "int_unit: fast outcome flags disagree with outcome.reason");
            end
        end
    end
`endif
endmodule
`endif // INT_UNIT_SV
