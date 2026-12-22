// branch_predictor_tb case undo: squashes that undo several RAS operations.
// - An undo step in the cycle of two pushes. Four calls push entries 1 to 4.
//   On the wrong path three returns pop 4, 3 and 2, five calls write 2 to 6,
//   and two returns pop 6 and 5. The squash restores one entry per cycle from
//   its own cycle on, oldest pop first, so the third restore (entry 2) meets
//   the lookup two cycles after the squash, which pushes entries 5 and 6,
//   entry 6 in the bank of entry 2. The pushes also supersede the pending
//   restores of 6 and 5.
// - The RAS wrapped around, so that the entry above the top is the oldest
//   one. A lookup that fetch2 does not send leaves the pending restore of
//   that entry in place, and a call behind a taken branch does not write it.
// - Two undone pops of one entry on both sides of the slot of the squash
//   before: the entry ends with the older value.
// - Two wrong-path calls and three returns: the squash restores the entries
//   of the two calls in its cycle and the next, and the entry of the oldest
//   return, which a later wrong-path call has overwritten, two cycles after
//   the squash. A return in that cycle reads the overwritten entry, where gem5
//   has restored it; a return after the last step reads the restored one.
// The model agrees except for that return.
// Run: make sim source/core_tiles/minor/core.toml BENCH=branch_predictor_tb

task automatic undo_meets_pushes();
    localparam int DEEP = 4;
    branch_info_t lanes [LOOKUPS];
    int branch_position;

    for (int call = 0; call < DEEP; call++) begin
        push(32'h700 + 16 * call);
    end
    open_wrong_path(branch_position);
    for (int index = 0; index < 3; index++) begin
        pop(32'h704 + 16 * (DEEP - 1 - index), "wrong-path return");
    end
    for (int call = 0; call < 5; call++) begin
        push(32'h7a0 + 4 * call);
    end
    pop(32'h7b4, "wrong-path return to the fifth call");
    pop(32'h7b0, "wrong-path return to the fourth call");
    resolve(branch_position, BRANCH_UNPREDICTED, 32'h7c0, 1);
    lanes[0] = make_branch(32'h7c0, 1'b0, 1'b1, 1'b0);
    lanes[1] = make_branch(32'h7d0, 1'b0, 1'b1, 1'b0);
    lookup(lanes, 2, 2);
    if (last_class !== 2) begin
        fail("the fixture expects an undo step in the cycle of the two pushes");
    end
    idle(SETTLE);
    lanes[0] = make_branch(32'h7e0, 1'b0, 1'b0, 1'b1);
    lanes[1] = make_branch(32'h7e4, 1'b0, 1'b0, 1'b1);
    lookup(lanes, 2, 2);
    expect_prediction(0, 1'b1, 32'h7d4, "return to the second push");
    expect_prediction(1, 1'b1, 32'h7c4, "return to the first push");
    for (int index = 0; index < 3; index++) begin
        pop(32'h704 + 16 * (DEEP - 1 - index), "return to a restored entry");
    end
    expect_exact("returns to restored entries");
    resolve(live.size() - 1, BRANCH_CORRECT, last_target[0], SETTLE);
endtask

task automatic undo_wrapped();
    branch_info_t lanes [LOOKUPS];
    int branch_position;

    for (int call = 0; call < STACK; call++) begin
        push(32'h800 + 16 * call);
    end
    open_wrong_path(branch_position);
    for (int index = 0; index < 3; index++) begin
        pop(32'h804 + 16 * (STACK - 1 - index), "wrong-path return");
    end
    // The fourth call writes the oldest entry, the return pops it and the
    // last call writes it again: the undo gives it the fourth call's address.
    for (int call = 0; call < 4; call++) begin
        push(32'h7a0 + 4 * call);
    end
    pop(32'h7b0, "wrong-path return to the fourth call");
    push(32'h7b8);
    resolve(branch_position, BRANCH_UNPREDICTED, 32'h7c0, 1);
    lanes[0] = make_branch(32'h7c0, 1'b0, 1'b1, 1'b0);
    lookup(lanes, 1, 0);
    idle(SETTLE);
    lanes[0] = make_branch(32'h7c8, 1'b1, 1'b0, 1'b0);
    lanes[1] = make_branch(32'h7cc, 1'b0, 1'b1, 1'b0);
    lookup(lanes, 2, 1);
    for (int index = 0; index < STACK - 1; index++) begin
        pop(32'h804 + 16 * (STACK - 1 - index), "return through the wrapped stack");
    end
    pop(32'h7b0, "return to the oldest entry");
    expect_exact("returns through the wrapped stack");
    resolve(live.size() - 1, BRANCH_CORRECT, last_target[0], SETTLE);
endtask

task automatic undo_across_old_start();
    localparam int SLOT_BITS = $clog2(RECORDS);
    branch_info_t lanes [LOOKUPS];
    logic [SLOT_BITS-1:0] squash_slot;
    int branch_position;

    open_wrong_path(branch_position);
    squash_slot = live[branch_position].id[SLOT_BITS-1:0];
    resolve(branch_position, BRANCH_UNPREDICTED, 32'h7c0, SETTLE);
    // Committed pairs up to four slots before squash_slot.
    for (int pair = 0; pair < (RECORDS - 4) / 2; pair++) begin
        push(32'h700);
        pop(32'h704, "return of a committed pair");
        resolve(live.size() - 1, BRANCH_CORRECT, last_target[0], SETTLE);
    end
    push(32'h710);
    open_wrong_path(branch_position);
    pop(32'h714, "wrong-path return");
    if (live[$].id[SLOT_BITS-1:0] !== squash_slot - 1'b1) begin
        fail("the fixture expects the first wrong-path pop one slot before the older squash");
    end
    push(32'h720);
    pop(32'h724, "wrong-path return to the wrong-path call");
    resolve(branch_position, BRANCH_UNPREDICTED, 32'h7c0, SETTLE);
    pop(32'h714, "return to the entry popped twice");
    expect_exact("return to the entry popped twice");
    resolve(live.size() - 1, BRANCH_CORRECT, last_target[0], SETTLE);
endtask

task automatic undo_before_return();
    branch_info_t lanes [LOOKUPS];
    int branch_position;

    push(32'h700);
    open_wrong_path(branch_position);
    push(32'h710);
    push(32'h720);
    pop(32'h724, "wrong-path return to the second call");
    pop(32'h714, "wrong-path return to the first call");
    pop(32'h704, "wrong-path return to the call before the branch");
    push(32'h730);
    resolve(branch_position, BRANCH_UNPREDICTED, 32'h7c0, 1);
    pop(32'h734, "return in the cycle of the third undo step");
    if (last_class !== 2) begin
        fail("the fixture expects the third undo step in the cycle of the return");
    end
    resolve(live.size() - 1, BRANCH_BAD_TARGET, 32'h704, SETTLE);
    push(32'h740);
    pop(32'h744, "return to the call after the undo");
    resolve(live.size() - 1, BRANCH_CORRECT, 32'h744, SETTLE);

    reset_case("undo");
    push(32'h700);
    open_wrong_path(branch_position);
    push(32'h710);
    push(32'h720);
    pop(32'h724, "wrong-path return to the second call");
    pop(32'h714, "wrong-path return to the first call");
    pop(32'h704, "wrong-path return to the call before the branch");
    push(32'h730);
    resolve(branch_position, BRANCH_UNPREDICTED, 32'h7c0, 2);
    pop(32'h704, "return after the last undo step");
    expect_exact("return after the last undo step");
    resolve(live.size() - 1, BRANCH_CORRECT, last_target[0], SETTLE);
endtask

task automatic case_undo();
    start_case("undo");
    undo_meets_pushes();
    reset_case("undo");
    undo_wrapped();
    reset_case("undo");
    undo_across_old_start();
    reset_case("undo");
    undo_before_return();
    report();
endtask
