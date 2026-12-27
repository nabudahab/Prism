// branch_predictor_tb cases integrated_directed and integrated_16_directed:
// tests the integrated fetch2 predictor configuration (RECORDS=32 and
// RECORDS=16, COMMIT_WINDOW=4, BANKED_BTB=1, CONSECUTIVE_LANES=1) with real
// lookup_line0/lookup_line1:
//   - banked BTB hits, tag-alias misses and consecutive-lane counter reads
//     across every 8-byte line offset h0 = 0..3 (both 16-bit and 32-bit
//     lane-0 instructions, including line-crossing lane 1)
//   - COMMIT_WINDOW = 4 burst commit with same-cycle counter forwarding
//   - CASE_RECORDS saturation: (CASE_RECORDS+1)-th prediction stands
//     unrecorded, its taken orphan outcome trains after older records leave,
//     its not-taken squash leaves the last recorded RAS pop intact, and a
//     2-lane lookup at CASE_RECORDS-1 live records records lane 0 only
//   - FIFO wrap-around across CASE_RECORDS slots and RAS undo recovery (2 pops
//     exact, return resolved not taken, and reset recovery after history_inexact)
// Run: make sim source/core_tiles/minor/core.toml BENCH=branch_predictor_tb

task automatic fill_integrated_records(input int count);
    branch_info_t lanes [LOOKUPS];

    lanes[0] = '{pc: 32'h104, compressed: 1'b1,
        flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};
    while (live.size() < count) begin
        lookup(lanes, 1, 1);
    end
endtask

task automatic case_integrated_directed(input string name);
    branch_info_t lanes [LOOKUPS];
    branch_info_t b0;
    branch_info_t b1;
    branch_info_t alias_b;
    branch_info_t unrecorded;
    predictor_id_t prev_id;

    start_case(name);

    // 1. Consecutive 2-lane lookups across all four 8-byte halfword offsets
    // h0 = 0..3 (16-bit and 32-bit lane 0, including crossing into line1).
    for (int off = 0; off < 4; off++) begin
        for (int comp = 0; comp < 2; comp++) begin
            word_t pc0;
            word_t pc1;
            word_t tgt0;
            word_t tgt1;

            // Small tables can share counters across trials. Each pair
            // starts with both counters at zero and an empty BTB.
            reset_case(name);
            pc0 = 32'h200 + 32'(off * 16 + off * 2) + 32'(comp * 32'h80);
            pc1 = pc0 + (comp ? 32'd2 : 32'd4);
            tgt0 = 32'h800 + 32'(off * 16 + comp * 8);
            tgt1 = 32'h900 + 32'(off * 16 + comp * 8);

            b0 = '{pc: pc0, compressed: 1'(comp),
                flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};
            b1 = '{pc: pc1, compressed: 1'b1,
                flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};

            // Train lane 1 to taken (counter 2) while lane 0 stays at 0.
            lanes[0] = b0;
            lanes[1] = b1;
            lookup(lanes, 2, 2);
            expect_prediction(0, 1'b0, '0, "consec lane0 untrained");
            expect_prediction(1, 1'b0, '0, "consec lane1 untrained");
            resolve(1, BRANCH_UNPREDICTED, tgt1, SETTLE);

            lookup(lanes, 2, 2);
            expect_prediction(1, 1'b0, '0, "consec lane1 counter 1");
            resolve(1, BRANCH_UNPREDICTED, tgt1, SETTLE);

            lookup(lanes, 2, 2);
            expect_prediction(0, 1'b0, '0, "consec lane0 still not taken");
            expect_prediction(1, 1'b1, tgt1, "consec lane1 taken via banked BTB");
            expect_exact("consec lane1 taken");
            resolve(1, BRANCH_CORRECT, tgt1, SETTLE);

            // Train lane 0 to taken (counter 2) and check BTB tag aliasing.
            lookup(lanes, 1, 1);
            resolve(0, BRANCH_UNPREDICTED, tgt0, SETTLE);
            lookup(lanes, 1, 1);
            resolve(0, BRANCH_UNPREDICTED, tgt0, SETTLE);
            lookup(lanes, 1, 1);
            expect_prediction(0, 1'b1, tgt0, "consec lane0 taken via banked BTB");
            expect_exact("consec lane0 taken");
            resolve(0, BRANCH_CORRECT, tgt0, SETTLE);

            // Same BTB bank and set as pc0, different tag (+BTB_ENTRIES).
            alias_b = b0;
            alias_b.pc = pc0 + 32'(SETS);
            lanes[0] = alias_b;
            lookup(lanes, 1, 1);
            expect_prediction(0, 1'b0, '0, "banked BTB tag alias misses");
            expect_exact("banked BTB tag alias");
            resolve(0, BRANCH_UNPREDICTED, tgt0 + 32'h40, SETTLE);
        end
    end

    // 2. COMMIT_WINDOW = 4 burst commit and immediate forwarding across
    // consecutive lanes while the committed records drain from the FIFO.
    reset_case(name);
    for (int i = 0; i < 6; i++) begin
        b0 = '{pc: 32'h300 + 32'(i * 4), compressed: 1'b0,
            flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};
        lanes[0] = b0;
        lookup(lanes, 1, 1);
        resolve(0, BRANCH_UNPREDICTED, 32'h700 + 32'(i * 4), SETTLE);
    end
    for (int i = 0; i < 6; i += 2) begin
        lanes[0] = '{pc: 32'h300 + 32'(i * 4), compressed: 1'b0,
            flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};
        lanes[1] = '{pc: 32'h304 + 32'(i * 4), compressed: 1'b0,
            flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};
        lookup(lanes, 2, 2);
    end
    // Commit all 6 records at once (record 5 taken -> counter 2; 0..4 not taken -> 0).
    resolve(5, BRANCH_UNPREDICTED, 32'h714, 1);
    lanes[0] = '{pc: 32'h310, compressed: 1'b0,
        flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};
    lanes[1] = '{pc: 32'h314, compressed: 1'b0,
        flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};
    lookup(lanes, 2, 2);
    expect_prediction(0, 1'b0, '0, "burst-committed lane0 trained down");
    expect_prediction(1, 1'b1, 32'h714, "burst-committed lane1 trained up");
    expect_exact("burst commit forwarding under COMMIT_WINDOW=4");
    resolve(1, BRANCH_CORRECT, 32'h714, SETTLE);

    // 3. FIFO wrap-around across CASE_RECORDS and 2-pop RAS undo recovery.
    reset_case(name);
    for (int i = 0; i < CASE_RECORDS - 4; i++) begin
        lanes[0] = '{pc: 32'h380, compressed: 1'b0,
            flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};
        lookup(lanes, 1, 1);
        resolve(0, BRANCH_UNPREDICTED, 32'h3c0, 2);
    end
    // Now head/next_id are near 12; allocate across the 16-entry wrap boundary.
    lanes[0] = '{pc: 32'h400, compressed: 1'b0,
        flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b1, is_return: 1'b0}}; // call pushes 0x404
    lanes[1] = '{pc: 32'h404, compressed: 1'b0,
        flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};
    lookup(lanes, 2, 2);
    lanes[0] = '{pc: 32'h408, compressed: 1'b0,
        flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b0, is_return: 1'b1}}; // pop 1
    lanes[1] = '{pc: 32'h40c, compressed: 1'b0,
        flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b0, is_return: 1'b1}}; // pop 2
    lookup(lanes, 2, 2);
    expect_prediction(0, 1'b1, 32'h404, "wrapped RAS pop 1");
    // Squash on the call (position 0): undoes both younger pops across wrap.
    resolve(0, BRANCH_UNPREDICTED, 32'h500, 1);
    lanes[0] = '{pc: 32'h408, compressed: 1'b0,
        flags: '{predicted: 1'b1, conditional: 1'b0, is_call: 1'b0, is_return: 1'b1}};
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h404, "wrapped RAS restored after 2 undone pops");
    expect_exact("wrapped RAS undo recovery");
    resolve(0, BRANCH_CORRECT, 32'h404, SETTLE);

    // 4. Saturation at CASE_RECORDS: next prediction stands unrecorded
    // with previous id, raises history_inexact, and trains via orphan path.
    reset_case(name);
    unrecorded = '{pc: 32'h140, compressed: 1'b0,
        flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};
    lanes[0] = unrecorded;
    lookup(lanes, 1, 1);
    resolve(0, BRANCH_UNPREDICTED, 32'h1f0, SETTLE);
    fill_integrated_records(CASE_RECORDS);
    prev_id = live[$].id;
    lanes[0] = unrecorded;
    lookup(lanes, 1, 1);
    if (last_id[0] !== {1'b0, prev_id[PREDICTOR_ID_W-2:0]}) begin
        fail($sformatf("17th prediction id %h, expected unrecorded prev_id %h",
            last_id[0], {1'b0, prev_id[PREDICTOR_ID_W-2:0]}));
    end
    if (!history_inexact) begin
        fail("saturation past 16 records did not set history_inexact");
    end
    resolve(CASE_RECORDS, BRANCH_UNPREDICTED, 32'h1f0, 2 * CASE_RECORDS);
    lanes[0] = unrecorded;
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h1f0, "orphan trained after 16-record drain");
    resolve(0, BRANCH_CORRECT, 32'h1f0, SETTLE);

    // 5. Saturation with CASE_RECORDS - 1 live records + 2-lane consecutive
    // lookup: lane 0 takes the last slot, lane 1 stands unrecorded, and a
    // not-taken squash of an unrecorded prediction preserves the last RAS pop.
    reset_case(name);
    if (history_inexact) begin
        fail("reset did not clear history_inexact");
    end
    lanes[0] = unrecorded;
    repeat (2) begin
        lookup(lanes, 1, 1);
        resolve(0, BRANCH_UNPREDICTED, 32'h1f0, SETTLE);
    end
    push(32'h700);
    push(32'h710);
    fill_integrated_records(CASE_RECORDS - 1);
    pop(32'h714, "slot-15 return before saturation");
    lanes[0] = unrecorded;
    lookup(lanes, 1, 1);
    expect_prediction(0, 1'b1, 32'h1f0, "taken unrecorded prediction at 16 live");
    if (last_id[0][PREDICTOR_ID_W-1] !== 1'b0) begin
        fail("expected unrecorded prediction at 16 live records");
    end
    resolve(CASE_RECORDS, BRANCH_BAD_PREDICTION, 32'h144, SETTLE);
    pop(32'h704, "RAS intact after unrecorded BAD_PREDICTION");

    reset_case(name);
    fill_integrated_records(CASE_RECORDS - 1);
    lanes[0] = '{pc: 32'h160, compressed: 1'b0,
        flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};
    lanes[1] = '{pc: 32'h164, compressed: 1'b0,
        flags: '{predicted: 1'b1, conditional: 1'b1, is_call: 1'b0, is_return: 1'b0}};
    lookup(lanes, 2, 2);
    if (last_id[0][PREDICTOR_ID_W-1] !== 1'b1 || last_id[1] !== {1'b0, last_id[0][PREDICTOR_ID_W-2:0]}) begin
        fail($sformatf("2-lane lookup at 15 live records gave ids %h and %h", last_id[0], last_id[1]));
    end
    resolve(0, BRANCH_UNPREDICTED, 32'h1f8, SETTLE);
    report();
endtask
