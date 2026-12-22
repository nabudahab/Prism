// branch_predictor_tb case released: one outcome commits many records, and
// every one trains its counter before the next lookup, as in gem5.
// - A squash releases changes that all raise or lower a counter at 1, three
//   not taken and the last one taken, and again with RECORDS of them. The
//   lookup two cycles later, the earliest fetch2 can make, sees the last one.
//   Every released counter keeps its value after the records have left.
// - A squash releases twelve updates of saturated counters and then one
//   change, which the same lookup sees.
// - A correct outcome releases one to three updates of the looked-up
//   counter in the cycle of the lookup, behind updates of other counters. The
//   records are of a branch that shares counter and BTB set with the
//   looked-up one, so it is predicted not taken whatever the counter. Two
//   updates also take the last record slot and slot 0, where the younger one
//   has the lower slot.
// - A correct outcome commits all RECORDS records in the cycle of a lookup.
// - A committed record and a younger one that is not committed train the
//   looked-up counter: the lookup sees the committed one only.
// Run: make sim source/core_tiles/minor/core.toml BENCH=branch_predictor_tb
localparam word_t FIRST_BRANCH = 32'h100;
localparam word_t TARGET = 32'h1c0;

task automatic lookup_one(input branch_info_t branch);
    branch_info_t lanes [LOOKUPS];

    lanes[0] = branch;
    lookup(lanes, 1, 1);
endtask

// Outcomes of branch until its counter, at 0 before, is at count.
task automatic train_to(input branch_info_t branch, input int count);
    for (int index = 0; index < count; index++) begin
        lookup_one(branch);
        resolve(live.size() - 1, index < 2 ? BRANCH_UNPREDICTED : BRANCH_CORRECT, TARGET, SETTLE);
    end
endtask

task automatic release_changes(input int changes);
    branch_info_t branches [RECORDS];

    for (int index = 0; index < changes; index++) begin
        branches[index] = make_branch(FIRST_BRANCH + 4 * index, 1'b1, 1'b0, 1'b0);
        train_to(branches[index], 1);
    end
    for (int index = 0; index < changes; index++) begin
        lookup_one(branches[index]);
        expect_prediction(0, 1'b0, '0, "branch at counter 1");
    end
    resolve(changes - 1, BRANCH_UNPREDICTED, TARGET, 1);
    lookup_one(branches[changes - 1]);
    expect_prediction(0, 1'b1, TARGET, "lookup two cycles after the squash, last change");
    resolve(0, BRANCH_CORRECT, TARGET, 2 * RECORDS);
    for (int index = 0; index < changes - 1; index++) begin
        train_to(branches[index], 1);
        lookup_one(branches[index]);
        expect_prediction(0, 1'b0, '0, "branch released at counter 0 and trained once");
        resolve(0, BRANCH_UNPREDICTED, TARGET, SETTLE);
        lookup_one(branches[index]);
        expect_prediction(0, 1'b1, TARGET, "branch released at counter 0 and trained twice");
        resolve(0, BRANCH_CORRECT, TARGET, SETTLE);
    end
endtask

task automatic release_saturated(input int saturated);
    branch_info_t changing;

    changing = make_branch(FIRST_BRANCH, 1'b1, 1'b0, 1'b0);
    train_to(changing, 1);
    for (int index = 1; index <= saturated; index++) begin
        lookup_one(make_branch(FIRST_BRANCH + 4 * index, 1'b1, 1'b0, 1'b0));
    end
    lookup_one(changing);
    resolve(saturated, BRANCH_UNPREDICTED, TARGET, 1);
    lookup_one(changing);
    expect_prediction(0, 1'b1, TARGET, "change behind saturated updates");
endtask

// The counter of branch, at 3, is lowered by updates of sharing records. They
// take the slots from first_slot on.
task automatic release_with_lookup(input int others, input int updates, input int first_slot);
    localparam int TRAINING = 4; // records that train branch and jump
    branch_info_t branch;
    branch_info_t sharing;
    branch_info_t jump;
    branch_info_t lanes [LOOKUPS];

    branch = make_branch(FIRST_BRANCH, 1'b1, 1'b0, 1'b0);
    sharing = make_branch(FIRST_BRANCH + COUNTERS, 1'b1, 1'b0, 1'b0);
    jump = make_branch(FIRST_BRANCH + 32'h80, 1'b0, 1'b0, 1'b0);
    train_to(make_branch(FIRST_BRANCH + 32'h84, 1'b1, 1'b0, 1'b0), first_slot - TRAINING - 2 * others);
    train_to(branch, 3);
    lookup_one(jump);
    resolve(0, BRANCH_UNPREDICTED, TARGET, SETTLE);
    for (int index = 1; index <= others; index++) begin
        train_to(make_branch(FIRST_BRANCH + 4 * index, 1'b1, 1'b0, 1'b0), 1);
    end
    for (int index = 1; index <= others; index++) begin
        lookup_one(make_branch(FIRST_BRANCH + 4 * index, 1'b1, 1'b0, 1'b0));
    end
    for (int index = 0; index < updates; index++) begin
        lookup_one(sharing);
        expect_prediction(0, 1'b0, '0, "sharing branch without a BTB entry");
        if (int'(last_id[0][PREDICTOR_ID_W-2:0]) % RECORDS !== (first_slot + index) % RECORDS) begin
            fail($sformatf("the fixture expects the sharing branch in slot %0d", (first_slot + index) % RECORDS));
        end
    end
    lookup_one(jump);
    expect_prediction(0, 1'b1, TARGET, "trained jump");
    lookup_one(sharing);
    lanes[0] = branch;
    step(others + updates, BRANCH_CORRECT, TARGET, lanes, 0, 1, 1);
    expect_prediction(0, updates < 2, TARGET, "lookup in the cycle of the outcome, beside a record not committed");
    idle(SETTLE);
    lookup_one(branch);
    expect_prediction(0, updates < 2, TARGET, "lookup after the records have left");
endtask

// The lookup finds no free record, and its prediction is gem5's nevertheless.
task automatic release_all_with_lookup();
    branch_info_t branch;
    branch_info_t sharing;
    branch_info_t jump;
    branch_info_t lanes [LOOKUPS];

    branch = make_branch(FIRST_BRANCH, 1'b1, 1'b0, 1'b0);
    sharing = make_branch(FIRST_BRANCH + COUNTERS, 1'b1, 1'b0, 1'b0);
    jump = make_branch(FIRST_BRANCH + 32'h80, 1'b0, 1'b0, 1'b0);
    train_to(branch, 3);
    lookup_one(jump);
    resolve(0, BRANCH_UNPREDICTED, TARGET, SETTLE);
    repeat (RECORDS - 3) begin
        lookup_one(make_branch(FIRST_BRANCH + 4, 1'b1, 1'b0, 1'b0));
    end
    repeat (2) begin
        lookup_one(sharing);
    end
    lookup_one(jump);
    lanes[0] = branch;
    step(RECORDS - 1, BRANCH_CORRECT, TARGET, lanes, 0, 1, 1);
    expect_prediction(0, 1'b0, '0, "lookup in the cycle that commits every record");
    if (last_id[0][PREDICTOR_ID_W-1] !== 1'b0) begin
        fail("the fixture expects RECORDS records before the last lookup");
    end
endtask

task automatic case_released();
    start_case("released");
    release_changes(4);
    reset_case("released");
    release_changes(RECORDS);
    reset_case("released");
    release_saturated(12);
    for (int updates = 1; updates <= 3; updates++) begin
        reset_case("released");
        release_with_lookup(6, updates, 16);
    end
    reset_case("released");
    release_with_lookup(6, 2, RECORDS - 1);
    reset_case("released");
    release_all_with_lookup();
    if (lookups[2] !== 0 || lookups[3] !== 0 || lookups[1] === 0) begin
        fail("the fixture expects lookups during commit_backlog and none in an inexact class");
    end
    report();
endtask
