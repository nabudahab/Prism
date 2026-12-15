// branch_predictor_tb case limit: outcomes of a prediction without a record.
// With RECORDS live records a prediction carries the previous id, so its
// outcome must not act on the previous record.
// - Its taken outcome trains its own counter after the older records, also
//   when a younger record commits before that, and leaves the previous
//   record's direction alone: that record trains its counter down.
// - Its not-taken outcome does not undo the previous record's pop.
// history_inexact is high from the unrecorded prediction on, so the checks
// are the expected predictions of the bench, not the model's.
// Run: make sim source/core_tiles/minor/core.toml BENCH=branch_predictor_tb

task automatic fill_records(input int count);
    branch_info_t lanes [LOOKUPS];

    lanes[0] = pool[1];
    while (live.size() < count) begin
        lookup(lanes, 1, 1);
    end
endtask

// An unrecorded prediction's taken outcome behind RECORDS records, CHANGING of
// which change their counters and leave one per cycle. They are the youngest
// records with changing_last, else the oldest: the records that leave
// together then reach up to the unrecorded prediction with unchanged
// counters.
task automatic train_unrecorded(input logic changing_last);
    localparam int CHANGING = 7;
    localparam int DRAIN = 3 * RECORDS / 2; // cycles in which every record leaves
    branch_info_t lanes [LOOKUPS];
    branch_info_t unrecorded;
    branch_info_t changing;

    unrecorded = make_branch(32'h140, 1'b1, 1'b0, 1'b0);
    lanes[0] = unrecorded;
    lookup(lanes, 1, 1);
    resolve(0, BRANCH_UNPREDICTED, 32'h1f0, SETTLE);
    for (int index = 0; index < CHANGING; index++) begin
        lanes[0] = make_branch(32'h600 + 4 * index, 1'b1, 1'b0, 1'b0);
        lookup(lanes, 1, 1);
        resolve(0, BRANCH_UNPREDICTED, 32'h680, SETTLE);
    end
    if (changing_last) begin
        fill_records(RECORDS - CHANGING);
    end
    for (int index = 0; index < CHANGING; index++) begin
        changing = make_branch(32'h600 + 4 * index, 1'b1, 1'b0, 1'b0);
        lanes[0] = changing;
        lookup(lanes, 1, 1);
    end
    fill_records(RECORDS);
    lanes[0] = unrecorded;
    lookup(lanes, 1, 1);
    if (last_id[0][PREDICTOR_ID_W-1] !== 1'b0) begin
        fail("the fixture expects a prediction without a record");
    end
    resolve(RECORDS, BRANCH_UNPREDICTED, 32'h1f0, 4);
    lanes[0] = pool[6];
    lookup(lanes, 1, 1);
    if (last_id[0][PREDICTOR_ID_W-1] !== 1'b1 || orphan_pending !== 1'b1) begin
        fail("the fixture expects a recorded prediction before the outcome without a record is trained");
    end
    resolve(0, BRANCH_UNPREDICTED, 32'h1e0, DRAIN);
    lanes[0] = unrecorded;
    lanes[1] = changing;
    lookup(lanes, 2, 2);
    expect_prediction(0, 1'b1, 32'h1f0, "branch trained by its unrecorded outcome");
    expect_prediction(1, 1'b0, '0, "record before the unrecorded prediction");
endtask

task automatic case_limit();
    branch_info_t lanes [LOOKUPS];
    branch_info_t unrecorded;

    unrecorded = make_branch(32'h140, 1'b1, 1'b0, 1'b0);
    start_case("limit");
    train_unrecorded(1'b1);
    reset_case("limit");
    train_unrecorded(1'b0);

    reset_case("limit");
    lanes[0] = unrecorded;
    repeat (2) begin
        lookup(lanes, 1, 1);
        resolve(0, BRANCH_UNPREDICTED, 32'h1f0, SETTLE);
    end
    push(32'h700);
    push(32'h710);
    fill_records(RECORDS - 1);
    pop(32'h714, "return before the unrecorded prediction");
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h1f0, "taken prediction without a record");
    if (last_id[0][PREDICTOR_ID_W-1] !== 1'b0) begin
        fail("the fixture expects a prediction without a record");
    end
    resolve(RECORDS, BRANCH_BAD_PREDICTION, 32'h144, SETTLE);
    pop(32'h704, "return after the unrecorded prediction's squash");
    report();
endtask
