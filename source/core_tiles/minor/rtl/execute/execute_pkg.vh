`ifndef EXECUTE_PKG_VH
`define EXECUTE_PKG_VH
`include "pipeline_pkg.vh"

// Records shared by execute and its functional units. They never leave
// execute; pipeline_pkg.vh owns the records on execute's ports.
package execute_pkg;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    // Result buses, indexed like the functional units: the integer,
    // multiply and divide units drive theirs and the memory unit's carries
    // load values. The miscellaneous unit, the last index, has none.
    localparam int BUS_COUNT = FU_MEM_INDEX + 1;
    localparam int FU_CODES = 1 << FU_W; // values of fu_index_t

    // Scoreboard countdowns hold cycles until a destination returns.
    localparam int LATENCY_W = $clog2(RETURN_LAT_MAX + 1);
    typedef logic [LATENCY_W-1:0] latency_t;

    // A source operand. value is meaningful only with ready; otherwise the
    // operand waits until the result bus of unit, the unit that computes it,
    // carries tag.
    typedef struct packed {
        logic ready;
        tag_t tag;
        fu_index_t unit;
        word_t value;
    } operand_t;

    // The value on one unit's bus. An index without a bus reads the last one, so
    // that the select is a plain multiplexer.
    function automatic word_t bus_value(input result_t [BUS_COUNT-1:0] buses, input fu_index_t unit);
        word_t [FU_CODES-1:0] choices;

        for (int code = 0; code < FU_CODES; code++) begin
            choices[code] = buses[code < BUS_COUNT ? code : BUS_COUNT - 1].value;
        end
        return choices[unit];
    endfunction

    // Whether unit's bus carries the result of tag. The memory unit's bus
    // settles last, so every bus compares before unit selects.
    function automatic logic bus_delivers(
        input result_t [BUS_COUNT-1:0] buses,
        input fu_index_t unit,
        input tag_t tag
    );
        logic [FU_CODES-1:0] hits; // low for an index without a bus

        hits = '0;
        for (int code = 0; code < BUS_COUNT; code++) begin
            hits[code] = buses[code].valid && buses[code].tag == tag;
        end
        return hits[unit];
    endfunction

    // Staged-bus delivery check: buses and unit are both registered, so
    // selecting the bus first uses one comparator instead of BUS_COUNT.
    function automatic logic staged_bus_delivers(
        input result_t [BUS_COUNT-1:0] buses,
        input fu_index_t unit,
        input tag_t tag
    );
        logic [FU_CODES-1:0] valids;
        tag_t [FU_CODES-1:0] tags;

        valids = '0;
        for (int code = 0; code < FU_CODES; code++) begin
            if (code < BUS_COUNT) begin
                valids[code] = buses[code].valid;
                tags[code] = buses[code].tag;
            end
            else begin
                tags[code] = buses[BUS_COUNT - 1].tag;
            end
        end
        return valids[unit] && tags[unit] == tag;
    endfunction

    // Integer unit work: ALU operations, conditional branches, JAL and JALR.
    typedef struct packed {
        tag_t tag;
        uop_kind_t kind;
        word_t pc;
        logic compressed;
        word_t imm;
        aluop_t alu_op;
        alu_a_select_t alu_a;
        logic alu_b_imm;
        branch_condition_t condition;
        logic predicted_taken;
        word_t predicted_target;
    } int_operation_t;

    typedef struct packed {
        tag_t tag;
        mulop_t op;
    } mul_operation_t;

    typedef struct packed {
        tag_t tag;
        divop_t op;
    } div_operation_t;

    // A load or store between issue and its transfer to the memory unit; its
    // operand queue holds the address, base plus offset, as one operand.
    // wait_tag is gem5's instToWaitFor: the youngest in-flight writer of a
    // source, or a younger FENCE, at issue. The access may enter the memory
    // unit only while no in-flight micro-op ahead of it holds that tag.
    typedef struct packed {
        tag_t tag;
        logic store;
        access_size_t size;
        logic load_unsigned;
        logic wait_valid;
        tag_t wait_tag;
    } memory_operation_t;

    // What gem5's tryToBranch decides for an instruction that does not
    // trap and is not forced to branch by serialize_after. reason is
    // BRANCH_NONE, BRANCH_CORRECT, BRANCH_UNPREDICTED, BRANCH_BAD_TARGET or
    // BRANCH_BAD_PREDICTION; taken is gem5's must_branch.
    typedef struct packed {
        word_t next_pc;
        logic taken;
        branch_reason_t reason;
    } branch_outcome_t;

    function automatic word_t sequential_pc(input word_t pc, input logic compressed);
        return pc + (compressed ? 32'd2 : 32'd4);
    endfunction

    // gem5 compares the next PC with the sequential PC, not the taken flag of
    // a condition: a taken branch to pc+size counts as not taken.
    function automatic branch_outcome_t resolve_branch(input word_t next_pc, input word_t pc,
            input logic compressed, input logic predicted_taken, input word_t predicted_target);
        branch_outcome_t outcome;
        outcome.next_pc = next_pc;
        outcome.taken = next_pc != sequential_pc(pc, compressed);
        if (predicted_taken) begin
            if (!outcome.taken) begin
                outcome.reason = BRANCH_BAD_PREDICTION;
            end
            else if (predicted_target == next_pc) begin
                outcome.reason = BRANCH_CORRECT;
            end
            else begin
                outcome.reason = BRANCH_BAD_TARGET;
            end
        end
        else if (outcome.taken) begin
            outcome.reason = BRANCH_UNPREDICTED;
        end
        else begin
            outcome.reason = BRANCH_NONE;
        end
        return outcome;
    endfunction
endpackage
`endif // EXECUTE_PKG_VH
