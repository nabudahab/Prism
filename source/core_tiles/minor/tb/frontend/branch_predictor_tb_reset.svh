// branch_predictor_tb case reset: the memories keep their contents through a
// reset, and no prediction reads them before they are written again.
// A trained branch, a jump with a BTB entry, two pushed calls and live
// records are followed by a reset; the branch, the jump and a return then
// predict not taken, records restart at id zero, and the branch trains again
// from counter 0. A second trained branch shares the valid-bit words of the
// first one; it stays untrained when the first is trained after the reset,
// and each keeps its counter while the other trains. A branch whose taken
// squash wrote the BTB reads counter 1 while older commits delay its own
// write to the table, whether or not the neighbour is trained since the reset.
// Run: make sim source/core_tiles/minor/core.toml BENCH=branch_predictor_tb

// pool[0] at counter 3 before a reset, then four older branches that each
// change their counter and commit with pool[0]'s first outcome: the lookup two
// cycles later hits the BTB entry, and the table has no counter of pool[0]
// since the reset.
task automatic reset_with_backlog(input branch_info_t neighbour, input logic neighbour_trained);
    branch_info_t lanes [LOOKUPS];
    branch_info_t older;

    reset_case("reset");
    lanes[0] = pool[0];
    repeat (3) begin
        lookup(lanes, 1, 1);
        resolve(0, last_taken[0] ? BRANCH_CORRECT : BRANCH_UNPREDICTED, 32'h200, SETTLE);
    end
    reset_case("reset");
    if (neighbour_trained) begin
        lanes[0] = neighbour;
        lookup(lanes, 1, 1);
        resolve(0, BRANCH_UNPREDICTED, 32'h280, SETTLE);
    end
    older = pool[0];
    for (int index = 0; index < 4; index++) begin
        older.pc = 32'h180 + 4 * index;
        lanes[0] = older;
        lookup(lanes, 1, 1);
        resolve(0, BRANCH_UNPREDICTED, 32'h1c0, SETTLE);
    end
    for (int index = 0; index < 4; index++) begin
        older.pc = 32'h180 + 4 * index;
        lanes[0] = older;
        lookup(lanes, 1, 1);
        expect_prediction(0, 1'b0, '0, "older branch at counter 1");
    end
    lanes[0] = pool[0];
    lookup(lanes, 1, 1);
    resolve(4, BRANCH_UNPREDICTED, 32'h200, 1);
    lookup(lanes, 1, 1);
    if (last_class !== 1) begin
        fail($sformatf("lookup behind four changing commits is in status class %0d, expected 1", last_class));
    end
    expect_prediction(0, 1'b0, '0, "beq at counter 1, trained once since the reset");
endtask

task automatic case_reset();
    branch_info_t lanes [LOOKUPS];
    branch_info_t neighbour;

    neighbour = pool[0];
    neighbour.pc = 32'h108;
    start_case("reset");
    lanes[0] = neighbour;
    repeat (3) begin
        lookup(lanes, 1, 1);
        resolve(0, last_taken[0] ? BRANCH_CORRECT : BRANCH_UNPREDICTED, 32'h280, SETTLE);
    end
    lanes[0] = pool[0];
    repeat (3) begin
        lookup(lanes, 1, 1);
        resolve(0, last_taken[0] ? BRANCH_CORRECT : BRANCH_UNPREDICTED, 32'h200, SETTLE);
    end
    lanes[0] = pool[5];
    lookup(lanes, 1, 1);
    resolve(0, BRANCH_UNPREDICTED, 32'h600, SETTLE);
    lanes[0] = pool[2];
    lanes[1] = pool[9];
    lookup(lanes, 2, 2);
    lanes[0] = pool[0];
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h200, "trained beq before the reset");

    reset_case("reset");
    lanes[0] = pool[0];
    lanes[1] = pool[5];
    lookup(lanes, 2, 2);
    expect_prediction(0, 1'b0, '0, "beq after the reset");
    expect_prediction(1, 1'b0, '0, "jump after the reset");
    if (last_id[0] !== {1'b1, (PREDICTOR_ID_W-1)'(0)}) begin
        fail($sformatf("the first record after the reset has id %h", last_id[0]));
    end
    lanes[0] = pool[3];
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b0, '0, "return with an empty RAS after the reset");
    resolve(0, BRANCH_UNPREDICTED, 32'h200, SETTLE);
    lanes[0] = pool[0];
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b0, '0, "beq at counter 1 after the reset");
    resolve(0, BRANCH_UNPREDICTED, 32'h200, SETTLE);
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h200, "beq trained again");
    expect_exact("beq trained again");
    lanes[1] = neighbour;
    lookup(lanes, 2, 2);
    expect_prediction(1, 1'b0, '0, "neighbour not trained since the reset");
    resolve(live.size() - 1, BRANCH_UNPREDICTED, 32'h280, SETTLE);
    lanes[0] = neighbour;
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b0, '0, "neighbour at counter 1 after the reset");
    resolve(live.size() - 1, BRANCH_UNPREDICTED, 32'h280, SETTLE);
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h280, "neighbour trained again");
    lanes[0] = pool[0];
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h200, "beq after its neighbour trained");

    reset_with_backlog(neighbour, 1'b0);
    reset_with_backlog(neighbour, 1'b1);
    report();
endtask
