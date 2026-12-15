`ifndef INT_UNIT_SV
`define INT_UNIT_SV
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"
`include "alu_if.vh"
`include "alu.sv"
`include "operand_queue.sv"

// One integer functional unit's datapath: ALU operations, conditional
// branches, JAL and JALR. Issued operations wait in an operand queue of
// INT_OP_LAT entries and fire oldest first once both operands are captured,
// or with BYPASS in the cycle load_result carries the last missing one;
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
    parameter bit BYPASS = core_uarch_pkg::LOAD_USE_BYPASS != 0
) (
    input logic clk,
    input logic n_rst,
    input logic flush,
    input logic push,
    input execute_pkg::int_operation_t push_operation,
    input execute_pkg::operand_t [1:0] push_operands, // rs1, rs2
    input pipeline_pkg::result_t [execute_pkg::BUS_COUNT-1:0] buses,
    input pipeline_pkg::result_t load_result, // memory_result, the load data bus; read only with BYPASS
    output pipeline_pkg::result_t result, // rd value: ALU result or link address
    output execute_pkg::branch_outcome_t outcome // valid with result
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
    logic fire;

    operand_queue #(
        .DEPTH(INT_OP_LAT),
        .payload_t(int_operation_t),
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
        .head_valid(head_valid),
        .head_ready(head_ready),
        .head_payload(operation),
        .head_values(operands)
    );

    assign fire = head_ready;

    word_t rs1;
    word_t rs2;
    word_t link;
    word_t pc_target;
    logic condition_holds;
    word_t next_pc;

    assign rs1 = operands[0];
    assign rs2 = operands[1];

    alu_if arithmetic ();

    alu logic_unit (
        .aluif(arithmetic)
    );

    always_comb begin
        case (operation.alu_a)
            A_PC: begin
                arithmetic.port_a = operation.pc;
            end

            A_ZERO: begin
                arithmetic.port_a = '0;
            end

            default: begin
                arithmetic.port_a = rs1;
            end
        endcase
        arithmetic.port_b = operation.alu_b_imm ? operation.imm : rs2;
        arithmetic.op = operation.alu_op;
    end

    // Bit 0 of the condition inverts EQ, LT and LTU into NE, GE and GEU.
    always_comb begin
        case (operation.condition)
            CONDITION_EQ, CONDITION_NE: begin
                condition_holds = rs1 == rs2;
            end

            CONDITION_LT, CONDITION_GE: begin
                condition_holds = $signed(rs1) < $signed(rs2);
            end

            default: begin
                condition_holds = rs1 < rs2;
            end
        endcase
        condition_holds = condition_holds ^ operation.condition[0];
    end

    assign link = sequential_pc(operation.pc, operation.compressed);
    assign pc_target = operation.pc + operation.imm;

    always_comb begin
        case (operation.kind)
            KIND_BRANCH: begin
                next_pc = condition_holds ? pc_target : link;
            end

            KIND_JAL: begin
                next_pc = pc_target;
            end

            KIND_JALR: begin
                next_pc = (rs1 + operation.imm) & ~32'd1;
            end

            default: begin
                next_pc = link;
            end
        endcase
    end

    always_comb begin
        result.valid = fire;
        result.tag = operation.tag;
        if (operation.kind == KIND_JAL || operation.kind == KIND_JALR) begin
            result.value = link;
        end
        else begin
            result.value = arithmetic.port_out;
        end
        outcome = resolve_branch(next_pc, operation.pc, operation.compressed,
            operation.predicted_taken, operation.predicted_target);
    end
endmodule
`endif // INT_UNIT_SV
