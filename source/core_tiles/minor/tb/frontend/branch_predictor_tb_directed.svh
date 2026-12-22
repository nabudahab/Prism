// branch_predictor_tb case directed, each step also compared with the model:
//   - beq 0x100 trains from 0 to taken and back, with BTB allocation on its
//     taken squashes; bne 0x500 shares its counter and BTB set but not the
//     tag
//   - a call and a return in one lookup chain through the RAS
//   - squashing c.jalr undoes two younger pops; the lookup two cycles later
//     sees the restored entry
//   - jal x1 at 0x0 pushes 0x4; jalr x0, 0(x1) at 0x8 pops it and resolves
//     not taken (x1 = 12), so gem5 restores its own pop and jalr x0, -8(x1)
//     at 0xc, two cycles later, predicts 0x4
//   - three branches whose commits all change their counters, seen by a
//     lookup two cycles after the update
//   - with RECORDS live records a further prediction stands unrecorded with
//     the previous id; its outcome trains its counter
//   - two predictions meet one free record: the second stands unrecorded and
//     the oldest record still trains its own counter
// The lookups after the squashes and the update are in a class that allows
// no difference.
// Run: make sim source/core_tiles/minor/core.toml BENCH=branch_predictor_tb

task automatic case_directed();
    branch_info_t lanes [LOOKUPS];
    branch_info_t call_zero;
    branch_info_t return_eight;
    branch_info_t return_twelve;
    branch_info_t first;
    branch_info_t second;
    branch_info_t third;
    branch_info_t fresh;
    predictor_id_t previous_id;

    start_case("directed");
    // beq 0x100: two taken outcomes train it to taken through the BTB.
    lanes[0] = pool[0];
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b0, '0, "untrained beq");
    resolve(0, BRANCH_UNPREDICTED, 32'h200, SETTLE);
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b0, '0, "beq at counter 1");
    resolve(0, BRANCH_UNPREDICTED, 32'h200, SETTLE);
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h200, "beq at counter 2");
    resolve(0, BRANCH_CORRECT, 32'h200, SETTLE);
    lookup(lanes, 1, 1);
    resolve(0, BRANCH_BAD_PREDICTION, 32'h104, SETTLE);
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h200, "beq at counter 2 after a not-taken commit");
    resolve(0, BRANCH_BAD_PREDICTION, 32'h104, SETTLE);
    // bne 0x500: counter 1 from beq, then its taken squash takes the BTB set.
    lanes[0] = pool[6];
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b0, '0, "bne sharing beq's counter at 1");
    resolve(0, BRANCH_UNPREDICTED, 32'h600, SETTLE);
    lanes[0] = pool[0];
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b0, '0, "beq at counter 2 missing on bne's BTB tag");
    resolve(0, BRANCH_UNPREDICTED, 32'h200, SETTLE);
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h200, "beq with its BTB entry back");
    resolve(0, BRANCH_CORRECT, 32'h200, SETTLE);

    // jal x1 at 0x300 and jalr x0, 0(x1) in one lookup.
    lanes[0] = pool[2];
    lanes[1] = pool[3];
    lookup(lanes, 2, 2);
    expect_prediction(0, 1'b0, '0, "jal x1 without a BTB entry");
    expect_prediction(1, 1'b1, 32'h304, "return in lane 1 after lane 0's call");
    resolve(0, BRANCH_UNPREDICTED, 32'h308, SETTLE);
    lanes[0] = pool[3];
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h304, "return after the call's squash removed it");
    expect_exact("return after the call's squash");
    resolve(0, BRANCH_CORRECT, 32'h304, SETTLE);

    // c.jalr x6 pushes 0x40c; c.jr x1 and jalr x0, 0(x1) pop. Squashing
    // c.jalr undoes both pops.
    lanes[0] = pool[9];
    lanes[1] = pool[0];
    lookup(lanes, 2, 2);
    lanes[0] = pool[8];
    lanes[1] = pool[3];
    lookup(lanes, 2, 2);
    expect_prediction(0, 1'b1, 32'h40c, "c.jr after c.jalr");
    resolve(0, BRANCH_UNPREDICTED, 32'h100, 1);
    lanes[0] = pool[8];
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h40c, "c.jr two cycles after the squash that undid two pops");
    expect_exact("c.jr two cycles after the squash");
    resolve(0, BRANCH_CORRECT, 32'h40c, SETTLE);

    // A return resolving not taken restores its own pop (gem5
    // BPredUnit::squash, bpred_unit.cc:611-614).
    call_zero = '{pc: 32'h0, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b1, is_return: 1'b0}}; // jal x1, 4
    return_eight = '{pc: 32'h8, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b0, is_return: 1'b1}}; // jalr x0, 0(x1)
    return_twelve = '{pc: 32'hc, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b0, is_return: 1'b1}}; // jalr x0, -8(x1)
    lanes[0] = call_zero;
    lookup(lanes, 1, 1);
    lanes[0] = return_eight;
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h4, "jalr x0, 0(x1) after jal x1, 4");
    resolve(1, BRANCH_BAD_PREDICTION, 32'hc, 1);
    lanes[0] = return_twelve;
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h4, "return after a return resolved not taken");
    expect_exact("return after a return resolved not taken");
    resolve(0, BRANCH_CORRECT, 32'h4, SETTLE);

    // Three branches at counter 1; one update commits all three, each
    // changing its counter, and a lookup two cycles later sees every one.
    first = '{pc: 32'h180, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}}; // beq
    second = '{pc: 32'h184, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}}; // bne
    third = '{pc: 32'h188, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}}; // blt
    lanes[0] = first;
    lookup(lanes, 1, 1);
    resolve(0, BRANCH_UNPREDICTED, 32'h1c0, SETTLE);
    lanes[0] = second;
    lookup(lanes, 1, 1);
    resolve(0, BRANCH_UNPREDICTED, 32'h1c4, SETTLE);
    lanes[0] = third;
    lookup(lanes, 1, 1);
    resolve(0, BRANCH_UNPREDICTED, 32'h1c8, SETTLE);
    lanes[0] = first;
    lanes[1] = second;
    lookup(lanes, 2, 2);
    lanes[0] = third;
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b0, '0, "third branch at counter 1");
    resolve(2, BRANCH_UNPREDICTED, 32'h1c8, 1);
    lanes[0] = first;
    lanes[1] = third;
    lookup(lanes, 2, 2);
    expect_prediction(0, 1'b0, '0, "first branch trained down to 0");
    expect_prediction(1, 1'b1, 32'h1c8, "third branch trained up to 2");
    expect_exact("lookup two cycles after three changing commits");
    resolve(1, BRANCH_CORRECT, 32'h1c8, SETTLE);

    // RECORDS live records, then an unrecorded prediction whose outcome
    // trains its counter from 1 to 2.
    fresh = '{pc: 32'h140, compressed: 1'b0, flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}}; // beq
    lanes[0] = fresh;
    lookup(lanes, 1, 1);
    resolve(0, BRANCH_UNPREDICTED, 32'h1f0, SETTLE);
    lanes[0] = pool[1];
    lanes[1] = make_branch(32'h108, 1'b1, 1'b0, 1'b0);
    while (live.size() < RECORDS) begin
        lookup(lanes, 2, 2);
    end
    previous_id = live[$].id;
    lanes[0] = fresh;
    lookup(lanes, 1, 1);
    if (last_id[0] !== {1'b0, previous_id[PREDICTOR_ID_W-2:0]}) begin
        fail($sformatf("prediction beyond %0d records has id %h, expected the previous id %h without the record bit",
            RECORDS, last_id[0], previous_id));
    end
    expect_prediction(0, 1'b0, '0, "unrecorded beq at counter 1");
    resolve(RECORDS, BRANCH_UNPREDICTED, 32'h1f0, 2 * RECORDS);
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h1f0, "beq trained by its unrecorded outcome");
    resolve(0, BRANCH_CORRECT, 32'h1f0, SETTLE);

    // RECORDS - 1 live records, the oldest an untrained branch, then two
    // predictions in one lookup.
    fresh.pc = 32'h150;
    lanes[0] = fresh;
    lookup(lanes, 1, 1);
    lanes[0] = pool[1];
    lanes[1] = make_branch(32'h108, 1'b1, 1'b0, 1'b0);
    while (live.size() < RECORDS - 1) begin
        lookup(lanes, 2, 2);
    end
    lookup(lanes, 2, 2);
    if (last_id[0][PREDICTOR_ID_W-1] !== 1'b1 || last_id[1] !== {1'b0, last_id[0][PREDICTOR_ID_W-2:0]}) begin
        fail($sformatf("two predictions for one free record have ids %h and %h", last_id[0], last_id[1]));
    end
    resolve(0, BRANCH_UNPREDICTED, 32'h1f8, SETTLE);
    lanes[0] = fresh;
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b0, '0, "oldest branch at counter 1");
    resolve(0, BRANCH_UNPREDICTED, 32'h1f8, SETTLE);
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h1f8, "oldest branch trained from its record");
    resolve(0, BRANCH_CORRECT, 32'h1f8, SETTLE);
    report();
endtask
