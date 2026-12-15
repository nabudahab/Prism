`ifndef BRANCH_PREDICTOR_REFERENCE
`define BRANCH_PREDICTOR_REFERENCE
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "pipeline_pkg.vh"
`include "frontend_pkg.vh"

// Behavioural model of gem5's BPredUnit as Minor's fetch2 uses it, with
// LocalBP, SimpleBTB, ReturnAddrStack, no indirect predictor,
// instShiftAmt = 0, requiresBTBHit = False and updateBTBAtSquash = True
// (src/cpu/pred/bpred_unit.cc, 2bit_local.cc, simple_btb.cc, btb_entry.hh,
// ras.cc; src/cpu/minor/fetch2.cc). The prediction history is unbounded.
// Simulation only.
//
// Ports mirror branch_predictor's, so the model can sit beside one in any
// bench: it reads the same lookup lanes, allocate and outcome, and the
// predictor's predict_id to name its history entries the way outcomes name
// them. At each clock edge it applies the cycle's outcome
// (Fetch2::updateBranchPrediction runs before the cycle's lookups), then
// predicts every allocated lane in lane order, and registers what gem5
// predicts for those lanes on expected_*. Compare them with the predictor's
// outputs sampled at the same edge. expected_target is meaningful with
// expected_taken.
//
// An outcome with the record bit set names the history entry allocated with
// that predict_id; one without it names the oldest entry allocated with the
// same predict_id and pc. unmatched_outcomes counts outcomes that name no
// entry; the model ignores them.
//
// The table geometries default to the package's.
module branch_predictor_reference #(
    parameter int BP_COUNTERS = core_uarch_pkg::BP_COUNTERS,
    parameter int BTB_ENTRIES = core_uarch_pkg::BTB_ENTRIES,
    parameter int RAS_ENTRIES = core_uarch_pkg::RAS_ENTRIES
) (
    input  logic clk,
    input  logic n_rst,
    input  logic [core_uarch_pkg::DECODE_WIDTH-1:0] lookup_valid,
    input  riscv_pkg::word_t [core_uarch_pkg::DECODE_WIDTH-1:0] lookup_pc,
    input  logic [core_uarch_pkg::DECODE_WIDTH-1:0] lookup_compressed,
    input  frontend_pkg::control_flags_t [core_uarch_pkg::DECODE_WIDTH-1:0] lookup_flags,
    input  pipeline_pkg::predictor_id_t [core_uarch_pkg::DECODE_WIDTH-1:0] predict_id,
    input  logic [core_uarch_pkg::DECODE_WIDTH-1:0] allocate,
    input  pipeline_pkg::branch_t outcome,
    output logic [core_uarch_pkg::DECODE_WIDTH-1:0] expected_valid, // lane allocated in the last cycle
    output riscv_pkg::word_t [core_uarch_pkg::DECODE_WIDTH-1:0] expected_pc,
    output logic [core_uarch_pkg::DECODE_WIDTH-1:0] expected_taken,
    output riscv_pkg::word_t [core_uarch_pkg::DECODE_WIDTH-1:0] expected_target,
    output int unsigned unmatched_outcomes
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import frontend_pkg::*;

    localparam int LANES = DECODE_WIDTH;
    localparam int BTB_SET_BITS = $clog2(BTB_ENTRIES);
    localparam int BTB_TAG_BITS = 16;

    typedef struct packed {
        logic valid; // a null entry gives no target
        word_t address;
    } ras_entry_t;

    // gem5 PredictorHistory with its RASHistory.
    typedef struct packed {
        int unsigned number; // gem5 seqNum
        predictor_id_t id; // the predictor's predict_id for this lane
        word_t pc;
        logic compressed;
        logic is_call;
        logic is_return;
        logic actually_taken;
        logic pushed;
        logic popped;
        int unsigned tos; // tos before the pop
        ras_entry_t popped_entry;
    } history_t;

    logic [1:0] counters [BP_COUNTERS];
    logic btb_valid [BTB_ENTRIES];
    logic [BTB_TAG_BITS-1:0] btb_tag [BTB_ENTRIES];
    word_t btb_target [BTB_ENTRIES];
    ras_entry_t ras [RAS_ENTRIES];
    int unsigned tos;
    history_t history [$]; // oldest first: gem5 predHist read from back to front
    int unsigned next_number;

    // 2bit_local.cc:151-154 with instShiftAmt = 0.
    function automatic int unsigned counter_index(input word_t pc);
        return pc & (BP_COUNTERS - 1);
    endfunction

    // btb_entry.hh:88-93 and 120-124: set pc[log2(entries)-1:0], 16-bit tag
    // above it.
    function automatic int unsigned btb_set(input word_t pc);
        return pc & (BTB_ENTRIES - 1);
    endfunction

    function automatic logic [BTB_TAG_BITS-1:0] btb_tag_of(input word_t pc);
        return BTB_TAG_BITS'(pc >> BTB_SET_BITS);
    endfunction

    function automatic word_t return_address(input word_t pc, input logic compressed);
        return pc + (compressed ? 32'd2 : 32'd4);
    endfunction

    // ras.cc:80-100: AddrStack push and pop.
    task automatic ras_push(input word_t address);
        tos = (tos + 1) % RAS_ENTRIES;
        ras[tos].valid = 1'b1;
        ras[tos].address = address;
    endtask

    task automatic ras_pop();
        tos = (tos + RAS_ENTRIES - 1) % RAS_ENTRIES;
    endtask

    // ras.cc:216-249: ReturnAddrStack::squash of one history entry.
    task automatic ras_squash(input history_t entry);
        if (entry.pushed) begin
            ras_pop();
        end
        if (entry.popped) begin
            tos = entry.tos;
            ras[tos] = entry.popped_entry;
        end
    endtask

    // 2bit_local.cc:115-138 with squashed = false.
    task automatic train(input word_t pc, input logic taken);
        int unsigned index;

        index = counter_index(pc);
        if (taken) begin
            counters[index] = counters[index] == 2'd3 ? 2'd3 : counters[index] + 2'd1;
        end
        else begin
            counters[index] = counters[index] == 2'd0 ? 2'd0 : counters[index] - 2'd1;
        end
    endtask

    // bpred_unit.cc:375-392 and 395-453: commit every entry numbered up to number,
    // oldest first. ReturnAddrStack::commit changes no stack state, and the
    // BTB is written at squash.
    task automatic update(input int unsigned number);
        history_t entry;

        while (history.size() != 0 && history[0].number <= number) begin
            entry = history.pop_front();
            train(entry.pc, entry.actually_taken);
        end
    endtask

    // bpred_unit.cc:521-656: squash(sn, target, taken).
    task automatic squash(input int unsigned number, input word_t target, input logic taken);
        history_t entry;

        // bpred_unit.cc:456-478 and 481-518: younger entries, youngest first.
        while (history.size() != 0 && history[$].number > number) begin
            entry = history.pop_back();
            ras_squash(entry);
        end
        if (history.size() == 0) begin
            return;
        end
        entry = history[$];
        // LocalBP::update with squashed = true changes nothing.
        entry.actually_taken = taken;
        // bpred_unit.cc:581-614. With requiresBTBHit = False, predict pushed
        // or popped for every call and return, so the taken repair finds RAS
        // history on each of them and changes nothing.
        if (!taken && (entry.pushed || entry.popped)) begin
            ras_squash(entry);
            entry.pushed = 1'b0;
            entry.popped = 1'b0;
        end
        // bpred_unit.cc:647 and 658-682: returns stay out of the BTB.
        if (taken && !entry.is_return) begin
            btb_valid[btb_set(entry.pc)] = 1'b1;
            btb_tag[btb_set(entry.pc)] = btb_tag_of(entry.pc);
            btb_target[btb_set(entry.pc)] = target;
        end
        history[$] = entry;
    endtask

    // Fetch2::updateBranchPrediction, fetch2.cc:128-188.
    task automatic apply_outcome();
        int position;
        logic recorded;
        int unsigned number;

        if (!outcome.valid_instruction || !outcome.tried_predict) begin
            return;
        end
        if (outcome.reason != BRANCH_CORRECT && outcome.reason != BRANCH_UNPREDICTED &&
                outcome.reason != BRANCH_BAD_PREDICTION && outcome.reason != BRANCH_BAD_TARGET) begin
            return;
        end
        recorded = outcome.predictor_id[PREDICTOR_ID_W-1];
        position = -1;
        for (int index = 0; index < history.size(); index++) begin
            if (position < 0 && history[index].id == outcome.predictor_id &&
                    (recorded || history[index].pc == outcome.pc)) begin
                position = index;
            end
        end
        if (position < 0) begin
            unmatched_outcomes++;
            return;
        end
        number = history[position].number;
        case (outcome.reason)
            BRANCH_UNPREDICTED: begin
                squash(number, outcome.target, 1'b1);
                update(number);
            end

            BRANCH_CORRECT: begin
                update(number);
            end

            BRANCH_BAD_PREDICTION: begin
                squash(number, outcome.target, 1'b0);
                update(number);
            end

            default: begin
                squash(number, outcome.target, 1'b1);
            end
        endcase
    endtask

    // bpred_unit.cc:126-372: predict one allocated lane.
    task automatic predict(input int lane);
        history_t entry;
        word_t pc;
        logic taken;
        logic have_target;
        word_t target;
        int unsigned set;

        pc = lookup_pc[lane];
        // bpred_unit.cc:151-183: an instruction that is not a conditional
        // control instruction is unconditional, ECALL included.
        taken = lookup_flags[lane].conditional ? counters[counter_index(pc)][1] : 1'b1;
        have_target = 1'b0;
        target = return_address(pc, lookup_compressed[lane]);
        // bpred_unit.cc:197-218.
        set = btb_set(pc);
        if (btb_valid[set] && btb_tag[set] == btb_tag_of(pc) && taken) begin
            have_target = 1'b1;
            target = btb_target[set];
        end
        entry = '0;
        entry.number = next_number;
        entry.id = predict_id[lane];
        entry.pc = pc;
        entry.compressed = lookup_compressed[lane];
        entry.is_call = lookup_flags[lane].is_call;
        entry.is_return = lookup_flags[lane].is_return;
        // bpred_unit.cc:233-266: a call pushes, else a return pops.
        if (lookup_flags[lane].is_call) begin
            entry.pushed = 1'b1;
            ras_push(return_address(pc, lookup_compressed[lane]));
        end
        else if (lookup_flags[lane].is_return) begin
            entry.popped = 1'b1;
            entry.tos = tos;
            entry.popped_entry = ras[tos];
            ras_pop();
            if (entry.popped_entry.valid) begin
                have_target = 1'b1;
                target = entry.popped_entry.address;
            end
        end
        // bpred_unit.cc:304-316: no target provider falls through.
        if (!have_target) begin
            taken = 1'b0;
            target = return_address(pc, lookup_compressed[lane]);
        end
        entry.actually_taken = taken;
        history.push_back(entry);
        next_number++;
        expected_valid[lane] = 1'b1;
        expected_pc[lane] = pc;
        expected_taken[lane] = taken;
        expected_target[lane] = target;
    endtask

    always @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            for (int index = 0; index < BP_COUNTERS; index++) begin
                counters[index] = 2'd0;
            end
            for (int index = 0; index < BTB_ENTRIES; index++) begin
                btb_valid[index] = 1'b0;
                btb_tag[index] = '0;
                btb_target[index] = '0;
            end
            for (int index = 0; index < RAS_ENTRIES; index++) begin
                ras[index] = '0;
            end
            tos = 0;
            history.delete();
            next_number = 0;
            unmatched_outcomes = 0;
            expected_valid = '0;
            expected_pc = '0;
            expected_taken = '0;
            expected_target = '0;
        end
        else begin
            apply_outcome();
            expected_valid = '0;
            for (int lane = 0; lane < LANES; lane++) begin
                if (lookup_valid[lane] && allocate[lane]) begin
                    predict(lane);
                end
            end
        end
    end
endmodule
`endif // BRANCH_PREDICTOR_REFERENCE
