`timescale 1ns/1ps
`include "pipeline_pkg.vh"
`include "frontend_pkg.vh"
`include "branch_predictor_reference.sv"

// branch_predictor beside a behavioural model of gem5's BPredUnit with
// Minor's LocalBP, SimpleBTB and ReturnAddrStack and an unbounded history
// (branch_predictor_reference). Both see the same lookup lanes, allocations
// and outcomes, driven after each falling edge. At every rising edge the
// bench samples the predictor's predictions for the allocated lanes, and one
// negedge later requires the model's taken flag, and target when taken, for
// each of them. Two status signals allow a difference: undo_backlog for
// returns, and history_inexact for every lookup. After an allowed difference
// the model's history holds another direction or target than the
// predictor's, so the bench compares again only after the next reset. It
// counts lookups and differences per class (exact, commit_backlog,
// undo_backlog, history_inexact, the highest one that applies) and prints
// them for each case; the first two classes allow no difference.
// Outcomes follow execute's rules: in program order, a predicted-taken record
// gets CORRECT, BAD_TARGET or BAD_PREDICTION, a not-taken one UNPREDICTED or
// no outcome, and no lookup comes in a squash cycle or the cycle after it.
// allocate_enable is high exactly in cycles that allocate a lane; in the
// other cycles allocate_if_sent carries every lookup_valid lane, as
// fetch2 drives it for a group it does not send, so the enable alone must
// suppress the allocation.
// Branches come from a pool of conditional branches, calls, returns,
// call-and-returns, jumps and an ECALL whose PCs alias in the counter table
// and BTB sets.
// Cases, each a named block with its own DUT, models and fixture. The
// directed ones fix the table geometries their addresses are written for:
//   directed (branch_predictor_tb_directed.svh): counter training and BTB
//     tag check; a call and return chained across lanes; a squash undoing
//     two pops seen two cycles later; a return resolving not taken restores
//     its own pop; three counter-changing commits seen by a lookup two
//     cycles after their update; a prediction beyond RECORDS live records
//     stands unrecorded and its outcome trains its counter; of two
//     predictions for one free record the second stands unrecorded
//   released (branch_predictor_tb_released.svh): an outcome that commits many
//     records trains all of their counters before the next lookup, one in
//     the outcome's own cycle included
//   undo (branch_predictor_tb_undo.svh): the third undo step of a squash in
//     the cycle of two pushes, which supersede later steps; undo steps in a
//     wrapped RAS beside calls that are not allocated; two undone pops of
//     one entry; a return that reads the entry the third step restores
//   limit (branch_predictor_tb_limit.svh): outcomes of predictions made
//     without a record leave the previous record alone
//   reset (branch_predictor_tb_reset.svh): tables, RAS and records written
//     before a reset are not seen after it
//   tables, tables_smallest, tables_few_counters
//     (branch_predictor_tb_tables.svh): the lowest and highest counter words
//     and BTB sets across a reset, in the core's geometry, in the smallest
//     one, and with the smallest counter table beside 512 BTB entries
//   random, random_smallest (branch_predictor_tb_random.svh): random lookups,
//     allocations, idle gaps and outcomes in both geometries; a segment
//     restarts with a reset once the model may differ
//   integrated_directed, integrated_16_directed
//     (branch_predictor_tb_integrated.svh),
//     integrated_random, integrated_16_random
//     (branch_predictor_tb_integrated_random.svh): direct tests of the
//     integrated fetch2 configuration (RECORDS=32 and RECORDS=16,
//     COMMIT_WINDOW=4, BANKED_BTB=1, CONSECUTIVE_LANES=1) with consecutive
//     line-crossing lookups, saturation, orphan training and recovery
// Run: make sim source/core_tiles/minor/core.toml BENCH=branch_predictor_tb
module branch_predictor_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import frontend_pkg::*;

    localparam int LANES = DECODE_WIDTH;
    localparam int RECORDS = 32;
    localparam int LOOKUPS = 2; // lanes a case passes to one lookup
    localparam int SETTLE = 12; // idle cycles that drain every commit and undo step the cases create

    // Each case has its own DUT and fixture. The cases run one after another,
    // and a fixture's clock runs only in its turn.
    localparam int CASES = 14;
    int turn; // position of the running case
    int failures; // failed cases

    // Table geometries of the cases. The directed cases, the first five, use
    // addresses written for one geometry. Cases 10..13 instantiate the
    // integrated fetch2 predictor configuration with RECORDS=32 and RECORDS=16.
    localparam int RECORD_COUNTS [CASES] = '{32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 16, 16};
    localparam int WINDOW_COUNTS [CASES] = '{2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 4, 4, 4, 4};
    localparam bit BANKED_FLAGS [CASES] = '{0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1};
    localparam bit CONSEC_FLAGS [CASES] = '{0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1};
    localparam int COUNTER_COUNTS [CASES] = '{1024, 1024, 1024, 1024, 1024, BP_COUNTERS, 32, 32, BP_COUNTERS, 32, BP_COUNTERS, BP_COUNTERS, BP_COUNTERS, BP_COUNTERS};
    localparam int SET_COUNTS [CASES] = '{512, 512, 512, 512, 512, BTB_ENTRIES, 8, 512, BTB_ENTRIES, 8, BTB_ENTRIES, BTB_ENTRIES, BTB_ENTRIES, BTB_ENTRIES};
    localparam int STACK_COUNTS [CASES] = '{16, 16, 16, 16, 16, RAS_ENTRIES, 2, 2, RAS_ENTRIES, 2, RAS_ENTRIES, RAS_ENTRIES, RAS_ENTRIES, RAS_ENTRIES};

    for (genvar index = 0; index < CASES; index++) begin : cases
        localparam int TURN = index;
        localparam int CASE_RECORDS = RECORD_COUNTS[index];
        localparam int CASE_WINDOW = WINDOW_COUNTS[index];
        localparam bit CASE_BANKED = BANKED_FLAGS[index];
        localparam bit CASE_CONSEC = CONSEC_FLAGS[index];
        localparam int COUNTERS = COUNTER_COUNTS[index];
        localparam int SETS = SET_COUNTS[index];
        localparam int STACK = STACK_COUNTS[index];

        logic clk;
        logic n_rst;
        logic [LANES-1:0] lookup_valid;
        word_t [LANES-1:0] lookup_pc;
        logic [LANES-1:0] lookup_compressed;
        control_flags_t [LANES-1:0] lookup_flags;
        logic [LANES-1:0] predict_taken;
        word_t [LANES-1:0] predict_target;
        predictor_id_t [LANES-1:0] predict_id;
        logic [LANES-1:0] allocate;
        logic allocate_enable;
        logic [LANES-1:0] allocate_if_sent;
        word_t [LANES-1:0] lookup_fall_through;
        branch_t outcome;

        assign allocate_enable = allocate != '0;
        assign allocate_if_sent = allocate_enable ? allocate : lookup_valid;

        for (genvar lane = 0; lane < LANES; lane++) begin : fall_throughs
            assign lookup_fall_through[lane] = lookup_pc[lane] + (lookup_compressed[lane] ? 32'd2 : 32'd4);
        end

        word_t dut_line0;
        word_t dut_line1;

        assign dut_line0 = CASE_CONSEC ? lookup_pc[0] : '0;
        assign dut_line1 = CASE_CONSEC ? {lookup_pc[0][31:3] + 29'd1, 3'b000} : '0;

        branch_predictor #(
            .RECORDS(CASE_RECORDS),
            .COMMIT_WINDOW(CASE_WINDOW),
            .BP_COUNTERS(COUNTERS),
            .BTB_ENTRIES(SETS),
            .RAS_ENTRIES(STACK),
            .BANKED_BTB(CASE_BANKED),
            .CONSECUTIVE_LANES(CASE_CONSEC)
        ) dut(
            .clk(clk),
            .n_rst(n_rst),
            .lookup_valid(lookup_valid),
            .lookup_pc(lookup_pc),
            .lookup_fall_through(lookup_fall_through),
            .lookup_flags(lookup_flags),
            .predict_taken(predict_taken),
            .predict_target(predict_target),
            .predict_id(predict_id),
            .allocate_if_sent(allocate_if_sent),
            .allocate_enable(allocate_enable),
            .outcome(outcome),
            .lookup_line0(dut_line0),
            .lookup_line1(dut_line1)
        );

        // The predictor's state that the cases read.
        logic history_inexact;
        logic orphan_pending;

        assign history_inexact = dut.history_inexact;
        assign orphan_pending = dut.orphan_pending;

        logic [LANES-1:0] expected_valid;
        word_t [LANES-1:0] expected_pc;
        logic [LANES-1:0] expected_taken;
        word_t [LANES-1:0] expected_target;
        int unsigned unmatched_outcomes;

        branch_predictor_reference #(
            .BP_COUNTERS(COUNTERS),
            .BTB_ENTRIES(SETS),
            .RAS_ENTRIES(STACK)
        ) gem5(
            .clk(clk),
            .n_rst(n_rst),
            .lookup_valid(lookup_valid),
            .lookup_pc(lookup_pc),
            .lookup_compressed(lookup_compressed),
            .lookup_flags(lookup_flags),
            .predict_id(predict_id),
            .allocate(allocate),
            .outcome(outcome),
            .expected_valid(expected_valid),
            .expected_pc(expected_pc),
            .expected_taken(expected_taken),
            .expected_target(expected_target),
            .unmatched_outcomes(unmatched_outcomes)
        );

        initial begin
            clk = 1'b0;
            n_rst = 1'b0;
            wait (turn == TURN);
            while (turn == TURN) begin
                #5;
                clk = ~clk;
            end
        end

        string case_name;

        bit failed; // the case has failed

        // A failed check ends its case: the next case starts, and the calling
        // process stays here.
        task automatic fail(input string what);
            if (!failed) begin
                $display("FAIL branch_predictor_tb %s: %s", case_name, what);
                failed = 1'b1;
                failures = failures + 1;
            end
            if (turn == TURN) begin
                turn = TURN + 1;
            end
            wait (turn == TURN);
        endtask

        task automatic end_case(input string name);
            if (!failed) begin
                $display("PASS branch_predictor_tb %s", name);
            end
            if (turn == TURN) begin
                turn = TURN + 1;
            end
        endtask

        // Comparison with the model. Classes: 0 exact, 1 commit_backlog,
        // 2 undo_backlog, 3 history_inexact.
        localparam int CLASSES = 4;
        logic [LANES-1:0] seen_valid;
        word_t [LANES-1:0] seen_pc;
        logic [LANES-1:0] seen_return;
        logic [LANES-1:0] seen_taken;
        word_t [LANES-1:0] seen_target;
        int seen_class;
        int lookups [CLASSES];
        int differences [CLASSES];
        logic out_of_step; // an allowed difference since the last reset

        always @(posedge clk) begin
            seen_valid <= n_rst ? lookup_valid & allocate : '0;
            seen_pc <= lookup_pc;
            for (int lane = 0; lane < LANES; lane++) begin
                seen_return[lane] <= lookup_flags[lane].is_return;
            end
            seen_taken <= predict_taken;
            seen_target <= predict_target;
            if (dut.history_inexact) begin
                seen_class <= 3;
            end
            else if (dut.undo_backlog) begin
                seen_class <= 2;
            end
            else if (dut.commit_backlog) begin
                seen_class <= 1;
            end
            else begin
                seen_class <= 0;
            end
        end

        // A lookup the model need not match: see the header.
        function automatic logic may_differ(input int lane);
            return seen_class == 3 || (seen_class == 2 && seen_return[lane]);
        endfunction

        always @(negedge clk) begin
            if (!n_rst) begin
                out_of_step = 1'b0;
            end
            else begin
                if (unmatched_outcomes !== 0) begin
                    fail("an outcome names no history entry of the model");
                end
                if (seen_valid !== expected_valid) begin
                    fail($sformatf("allocated lanes %b, model %b", seen_valid, expected_valid));
                end
                for (int lane = 0; lane < LANES; lane++) begin
                    if (seen_valid[lane]) begin
                        compare_lane(lane);
                    end
                end
            end
        end

        task automatic compare_lane(input int lane);
            lookups[seen_class]++;
            if (seen_pc[lane] !== expected_pc[lane]) begin
                fail($sformatf("lane %0d pc %h, model %h", lane, seen_pc[lane], expected_pc[lane]));
            end
            if (seen_taken[lane] !== expected_taken[lane] ||
                    (seen_taken[lane] && seen_target[lane] !== expected_target[lane])) begin
                differences[seen_class]++;
                if (!out_of_step && !may_differ(lane)) begin
                    fail($sformatf("lane %0d pc %h in status class %0d: taken %b target %h, gem5 predicts %b %h", lane,
                        seen_pc[lane], seen_class, seen_taken[lane], seen_target[lane], expected_taken[lane],
                        expected_target[lane]));
                end
                out_of_step = 1'b1;
            end
        endtask

        // Events that raise history_inexact: 0 an unrecorded prediction with
        // RECORDS records held, 1 an unrecorded prediction whose slot waits for
        // an undo step, 2 a squash while undo steps are pending, 3 a dropped
        // training outcome.
        localparam int CAUSES = 4;
        int inexact_causes [CAUSES];

        always @(posedge clk) begin
            if (n_rst && !dut.history_inexact) begin
                if ((allocate & ~dut.lane_recorded) != '0) begin
                    if (dut.undo_pending != '0) begin
                        inexact_causes[1]++;
                    end
                    else begin
                        inexact_causes[0]++;
                    end
                end
                if (dut.squash && dut.undo_pending != '0) begin
                    inexact_causes[2]++;
                end
                if (dut.update && !dut.own_recorded && dut.orphan_pending && !dut.orphan_due) begin
                    inexact_causes[3]++;
                end
            end
        end

        task automatic report();
            $display("branch_predictor_tb %s: %0d exact lookups; commit_backlog %0d lookups, %0d differ; undo_backlog %0d lookups, %0d differ; history_inexact %0d lookups, %0d differ",
                case_name, lookups[0], lookups[1], differences[1], lookups[2], differences[2], lookups[3],
                differences[3]);
        endtask

        // Branch pool. 0x500 shares 0x100's counter and BTB set; 0x300 shares
        // 0x100's BTB set with another tag. The jump at 0x504 shares 0x104's
        // counter and raises it between updates that lower it.
        typedef struct packed {
            word_t pc;
            logic compressed;
            control_flags_t flags;
        } branch_info_t;

        localparam int POOL = 11;
        branch_info_t pool [POOL];

        initial begin
            pool[0] = '{pc: 32'h100, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}}; // beq
            pool[1] = '{pc: 32'h104, compressed: 1'b1, flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}}; // c.beqz
            pool[2] = '{pc: 32'h300, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b1, is_return: 1'b0}}; // jal x1
            pool[3] = '{pc: 32'h308, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b0, is_return: 1'b1}}; // jalr x0, 0(x1)
            pool[4] = '{pc: 32'h30c, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b1, is_return: 1'b1}}; // jalr x1, 0(x5)
            pool[5] = '{pc: 32'h310, compressed: 1'b1, flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b0, is_return: 1'b0}}; // c.j
            pool[6] = '{pc: 32'h500, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}}; // bne
            pool[7] = '{pc: 32'h402, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b0, is_return: 1'b0}}; // ecall
            pool[8] = '{pc: 32'h406, compressed: 1'b1, flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b0, is_return: 1'b1}}; // c.jr x1
            pool[9] = '{pc: 32'h40a, compressed: 1'b1, flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b1, is_return: 1'b0}}; // c.jalr x6
            pool[10] = '{pc: 32'h504, compressed: 1'b1, flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b0, is_return: 1'b0}}; // c.j
        end

        // Allocated predictions that no outcome has removed, oldest first, as
        // execute would see them.
        typedef struct packed {
            predictor_id_t id;
            branch_info_t branch;
            logic taken; // predicted
            word_t target; // predicted, meaningful with taken
            logic resolved; // a BAD_TARGET outcome came for it
        } live_t;

        live_t live [$];
        logic [LOOKUPS-1:0] last_taken; // predictions of the last lookup
        word_t [LOOKUPS-1:0] last_target;
        predictor_id_t [LOOKUPS-1:0] last_id;
        int last_class; // the highest class of its cycles

        task automatic reset_case(input string name);
            case_name = name;
            n_rst = 1'b0;
            lookup_valid = '0;
            lookup_pc = '0;
            lookup_compressed = '0;
            lookup_flags = '0;
            allocate = '0;
            outcome = '0;
            live.delete();
            repeat (2) @(negedge clk);
            n_rst = 1'b1;
            @(negedge clk);
        endtask

        task automatic start_case(input string name);
            for (int index = 0; index < CLASSES; index++) begin
                lookups[index] = 0;
                differences[index] = 0;
            end
            for (int index = 0; index < CAUSES; index++) begin
                inexact_causes[index] = 0;
            end
            reset_case(name);
        endtask

        function automatic word_t fall_through(input branch_info_t branch);
            return branch.pc + (branch.compressed ? 32'd2 : 32'd4);
        endfunction

        // The outcome execute reports for live[position].
        function automatic branch_t outcome_for(input int position, input branch_reason_t reason, input word_t target);
            branch_t result;

            result = '0;
            result.reason = reason;
            result.target = target;
            result.valid_instruction = 1'b1;
            result.tried_predict = 1'b1;
            result.pc = live[position].branch.pc;
            result.compressed = live[position].branch.compressed;
            result.conditional = live[position].branch.flags.conditional;
            result.is_call = live[position].branch.flags.is_call;
            result.is_return = live[position].branch.flags.is_return;
            result.taken = reason != BRANCH_BAD_PREDICTION;
            result.predictor_id = live[position].id;
            return result;
        endfunction

        // One cycle: the outcome for live[position] (none when position < 0) and
        // lookups of branches[first] on in the first count lanes, of which the
        // first allocate_count are allocated.
        task automatic step(input int position, input branch_reason_t reason, input word_t target,
                input branch_info_t branches [LOOKUPS], input int first, input int count, input int allocate_count);
            logic squash;
            logic update;

            outcome = position < 0 ? '0 : outcome_for(position, reason, target);
            squash = position >= 0 && reason != BRANCH_CORRECT;
            update = position >= 0 && reason != BRANCH_BAD_TARGET;
            if (squash && count !== 0) begin
                fail("lookup in a squash cycle");
            end
            lookup_valid = '0;
            allocate = '0;
            for (int lane = 0; lane < count; lane++) begin
                lookup_valid[lane] = 1'b1;
                lookup_pc[lane] = branches[first + lane].pc;
                lookup_compressed[lane] = branches[first + lane].compressed;
                lookup_flags[lane] = branches[first + lane].flags;
                allocate[lane] = lane < allocate_count;
            end
            #1;
            @(posedge clk);
            for (int lane = 0; lane < count; lane++) begin
                last_taken[first + lane] = predict_taken[lane];
                last_target[first + lane] = predict_target[lane];
                last_id[first + lane] = predict_id[lane];
            end
            if (squash) begin
                while (live.size() > position + 1) begin
                    void'(live.pop_back());
                end
                live[position].resolved = 1'b1;
            end
            if (update) begin
                for (int index = 0; index <= position; index++) begin
                    void'(live.pop_front());
                end
            end
            for (int lane = 0; lane < allocate_count; lane++) begin
                live_t entry;

                entry.id = predict_id[lane];
                entry.branch = branches[first + lane];
                entry.taken = predict_taken[lane];
                entry.target = predict_target[lane];
                entry.resolved = 1'b0;
                live.push_back(entry);
            end
            @(negedge clk);
            outcome = '0;
            lookup_valid = '0;
            allocate = '0;
        endtask

        // Lookups of the first count branches in as few cycles as LANES allows.
        task automatic lookup(input branch_info_t branches [LOOKUPS], input int count, input int allocate_count);
            int lanes;
            int allocated;

            last_class = 0;
            for (int first = 0; first < count; first += LANES) begin
                lanes = count - first < LANES ? count - first : LANES;
                allocated = allocate_count - first < lanes ? allocate_count - first : lanes;
                step(-1, BRANCH_NONE, '0, branches, first, lanes, allocated > 0 ? allocated : 0);
                last_class = seen_class > last_class ? seen_class : last_class;
            end
        endtask

        task automatic idle(input int cycles);
            branch_info_t none [LOOKUPS];

            repeat (cycles) begin
                step(-1, BRANCH_NONE, '0, none, 0, 0, 0);
            end
        endtask

        // Outcome for live[position] alone, then settle idle cycles.
        task automatic resolve(input int position, input branch_reason_t reason, input word_t target, input int settle);
            branch_info_t none [LOOKUPS];

            step(position, reason, target, none, 0, 0, 0);
            idle(settle);
        endtask

        task automatic expect_prediction(input int lane, input logic taken, input word_t target, input string what);
            if (last_taken[lane] !== taken || (taken && last_target[lane] !== target)) begin
                fail($sformatf("%s: lane %0d predicts %b %h, expected %b %h", what, lane, last_taken[lane], last_target[lane],
                    taken, target));
            end
        endtask

        // The last lookup was of a class that allows no difference.
        task automatic expect_exact(input string what);
            if (last_class > 1) begin
                fail($sformatf("%s: lookup in status class %0d", what, last_class));
            end
        endtask

        function automatic branch_info_t make_branch(input word_t pc, input logic conditional, input logic is_call,
                input logic is_return);
            return '{pc: pc, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: conditional, is_call: is_call,
                is_return: is_return}};
        endfunction

        task automatic push(input word_t pc);
            branch_info_t lanes [LOOKUPS];

            lanes[0] = make_branch(pc, 1'b0, 1'b1, 1'b0);
            lookup(lanes, 1, 1);
        endtask

        task automatic pop(input word_t expected, input string what);
            branch_info_t lanes [LOOKUPS];

            lanes[0] = make_branch(32'h790, 1'b0, 1'b0, 1'b1);
            lookup(lanes, 1, 1);
            expect_prediction(0, 1'b1, expected, what);
        endtask

        // A conditional branch the outcome of which later squashes what follows.
        task automatic open_wrong_path(output int branch_position);
            branch_info_t lanes [LOOKUPS];

            lanes[0] = make_branch(32'h780, 1'b1, 1'b0, 1'b0);
            lookup(lanes, 1, 1);
            branch_position = live.size() - 1;
        endtask

        if (index == 0) begin : directed
            `include "branch_predictor_tb_directed.svh"

            initial begin : run
                wait (turn == TURN);
                case_directed();
                end_case("directed");
            end
        end

        if (index == 1) begin : released
            `include "branch_predictor_tb_released.svh"

            initial begin : run
                wait (turn == TURN);
                case_released();
                end_case("released");
            end
        end

        if (index == 2) begin : undo
            `include "branch_predictor_tb_undo.svh"

            initial begin : run
                wait (turn == TURN);
                case_undo();
                end_case("undo");
            end
        end

        if (index == 3) begin : limit
            `include "branch_predictor_tb_limit.svh"

            initial begin : run
                wait (turn == TURN);
                case_limit();
                end_case("limit");
            end
        end

        if (index == 4) begin : reset
            `include "branch_predictor_tb_reset.svh"

            initial begin : run
                wait (turn == TURN);
                case_reset();
                end_case("reset");
            end
        end

        if (index == 5) begin : tables
            `include "branch_predictor_tb_tables.svh"

            initial begin : run
                wait (turn == TURN);
                case_tables();
                end_case("tables");
            end
        end

        if (index == 6) begin : tables_smallest
            `include "branch_predictor_tb_tables.svh"

            initial begin : run
                wait (turn == TURN);
                case_tables();
                end_case("tables_smallest");
            end
        end

        if (index == 7) begin : tables_few_counters
            `include "branch_predictor_tb_tables.svh"

            initial begin : run
                wait (turn == TURN);
                case_tables();
                end_case("tables_few_counters");
            end
        end

        if (index == 8) begin : random
            `include "branch_predictor_tb_random.svh"

            initial begin : run
                wait (turn == TURN);
                case_random();
                end_case("random");
            end
        end

        if (index == 9) begin : random_smallest
            `include "branch_predictor_tb_random.svh"

            initial begin : run
                wait (turn == TURN);
                case_random();
                end_case("random_smallest");
            end
        end

        if (index == 10) begin : integrated_directed
            `include "branch_predictor_tb_integrated.svh"

            initial begin : run
                wait (turn == TURN);
                case_integrated_directed("integrated_directed");
                end_case("integrated_directed");
            end
        end

        if (index == 11) begin : integrated_random
            `include "branch_predictor_tb_integrated_random.svh"

            initial begin : run
                wait (turn == TURN);
                case_integrated_random("integrated_random");
                end_case("integrated_random");
            end
        end

        if (index == 12) begin : integrated_16_directed
            `include "branch_predictor_tb_integrated.svh"

            initial begin : run
                wait (turn == TURN);
                case_integrated_directed("integrated_16_directed");
                end_case("integrated_16_directed");
            end
        end

        if (index == 13) begin : integrated_16_random
            `include "branch_predictor_tb_integrated_random.svh"

            initial begin : run
                wait (turn == TURN);
                case_integrated_random("integrated_16_random");
                end_case("integrated_16_random");
            end
        end
    end

    initial begin : finish
        wait (turn == CASES);
        #1;
        if (failures != 0) begin
            $fatal(1, "branch_predictor_tb: %0d failed cases", failures);
        end
        $display("PASS branch_predictor_tb");
        $finish;
    end
endmodule
