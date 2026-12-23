// branch_predictor_tb case tables: the ends of both tables across a reset,
// which clears valid bits and keeps the memories. Each end is chosen by the
// table's own index range.
// - Counters: at each end a branch, another one of the same counter word and
//   a third one in the next word train to counter 3 before the reset. After
//   it every one restarts at counter 0: the first trains to taken, which
//   writes the group of valid bits, and the others still predict not taken
//   at counter 1; each keeps its counter while the others train. The three
//   take different BTB sets in every geometry.
// - BTB: at each end jumps fill at least two groups of valid bits. After the
//   reset every jump predicts not taken before its set is written; writing
//   the outermost set leaves the others of its group and the next group
//   empty. A jump predicts taken on a BTB hit whatever its counter, so a
//   valid bit left over from before the reset shows at once.
// Run: make sim source/core_tiles/minor/core.toml BENCH=branch_predictor_tb

task automatic train_once(input branch_info_t branch, input logic expected, input string what);
    branch_info_t lanes [LOOKUPS];

    lanes[0] = branch;
    lookup(lanes, 1, 1);
    expect_prediction(0, expected, 32'h1c0, what);
    resolve(live.size() - 1, expected ? BRANCH_CORRECT : BRANCH_UNPREDICTED, 32'h1c0, SETTLE);
endtask

// The branches' counters, by index.
task automatic edge_words(input int first, input int same_word, input int next_word);
    branch_info_t branches [3];

    branches[0] = make_branch(word_t'(first) << PC_ZERO_BITS, 1'b1, 1'b0, 1'b0);
    branches[1] = make_branch(word_t'(same_word) << PC_ZERO_BITS, 1'b1, 1'b0, 1'b0);
    branches[2] = make_branch(word_t'(next_word) << PC_ZERO_BITS, 1'b1, 1'b0, 1'b0);
    reset_case(case_name);
    foreach (branches[index]) begin
        train_once(branches[index], 1'b0, "before the reset, counter 0");
        train_once(branches[index], 1'b0, "before the reset, counter 1");
        train_once(branches[index], 1'b1, "before the reset, counter 2");
    end
    reset_case(case_name);
    train_once(branches[0], 1'b0, "first branch, counter 0");
    train_once(branches[0], 1'b0, "first branch, counter 1");
    train_once(branches[0], 1'b1, "first branch, counter 2");
    train_once(branches[1], 1'b0, "branch of the same word, counter 0");
    train_once(branches[2], 1'b0, "branch of the next word, counter 0");
    train_once(branches[1], 1'b0, "branch of the same word, counter 1");
    train_once(branches[2], 1'b0, "branch of the next word, counter 1");
    foreach (branches[index]) begin
        train_once(branches[index], 1'b1, "trained branch");
    end
endtask

function automatic branch_info_t jump_of_set(input int set);
    return make_branch(word_t'(set) << PC_ZERO_BITS, 1'b0, 1'b0, 1'b0);
endfunction

// A lookup that fetch2 does not send, so it leaves no record.
task automatic probe_set(input int set, input logic expected, input string what);
    branch_info_t lanes [LOOKUPS];

    lanes[0] = jump_of_set(set);
    lookup(lanes, 1, 0);
    expect_prediction(0, expected, 32'h1c0, $sformatf("BTB set %0d %s", set, what));
endtask

// The near sets from edge on, going up from set 0 or down from the last one.
task automatic edge_sets(input int edge_set, input int direction, input int near);
    reset_case(case_name);
    for (int index = 0; index < near; index++) begin
        train_once(jump_of_set(edge_set + direction * index), 1'b0, "jump before the reset");
        probe_set(edge_set + direction * index, 1'b1, "before the reset");
    end
    reset_case(case_name);
    for (int index = 0; index < near; index++) begin
        probe_set(edge_set + direction * index, 1'b0, "after the reset");
    end
    train_once(jump_of_set(edge_set), 1'b0, "outermost jump after the reset");
    for (int index = 0; index < near; index++) begin
        probe_set(edge_set + direction * index, index == 0, "with only the outermost set written");
    end
    for (int index = 1; index < near; index++) begin
        train_once(jump_of_set(edge_set + direction * index), 1'b0, "jump after the reset");
    end
    for (int index = 0; index < near; index++) begin
        probe_set(edge_set + direction * index, 1'b1, "written after the reset");
    end
endtask

task automatic case_tables();
    localparam int LAST_COUNTER = (COUNTERS >> PC_ZERO_BITS) - 1;
    localparam int HELD_SETS = SETS >> PC_ZERO_BITS;
    // branch_predictor has at most 32 groups of valid bits, so a sixteenth
    // of the sets spans two of them, as 16 sets do in a small table.
    localparam int SPAN = HELD_SETS / 16 > 16 ? HELD_SETS / 16 : 16;
    localparam int NEAR = HELD_SETS < SPAN ? HELD_SETS : SPAN;

    start_case($sformatf("tables, %0d counters, %0d BTB entries", COUNTERS, SETS));
    edge_words(0, 1, 6);
    edge_words(LAST_COUNTER, LAST_COUNTER - 1, LAST_COUNTER - 6);
    edge_sets(0, 1, NEAR);
    edge_sets(HELD_SETS - 1, -1, NEAR);
    report();
endtask
