// Case prediction of fetch2_tb, with the execute stub resolving branches.
// Line 0x100 holds jal x0, 0x200 then two c.li. The first pass predicts the
// jal not taken (empty BTB), so 0x104 follows in the next lane and execute
// redirects with UNPREDICTED, which writes the BTB. After an interrupt back
// to 0x100 the jal is predicted taken: it ends its group although 0x104 is
// in the same line, prediction_out carries the next prediction number and
// the target, and 0x200 leaves with that number (gem5 Fetch2::predictBranch,
// fetch2.cc:191-240, and the packing loop's exit on a prediction,
// fetch2.cc:300-305, 498-505). The bench compares prediction_out with the
// model in every cycle. The last part repeats the jump with decode accepting
// at random until a head line of the old prediction is dropped while decode
// is blocked (fetch2.cc:268-287 runs before the blocked check). A one-line
// buffer never holds such a line, so that part needs FETCH2_INPUT_BUFFER above 1.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch2_tb
task automatic case_prediction();
    int index;
    int mark;
    prediction_t jump_prediction;

    reset_case("prediction");
    org(32'h100);
    put32(rv_jal(0, 32'h100));
    put16(rvc_li(8, 1));
    put16(rvc_li(9, 2));
    auto_execute = 1'b1;
    start_source(32'h100);
    idle(20);
    source_enable = 1'b0;
    idle(10);
    expect_out(32'h100, 0, index);
    if (out_log[index].lane.predicted_taken !== 1'b0 || out_log[index].lane.tried_predict !== 1'b1) begin
        fail("first pass: the jal must be looked up and predicted not taken");
    end
    expect_order(32'h104, 0, out_log[index].cycle, 1, "first pass: the fall-through follows the jal");
    expect_out(32'h200, 0, index);
    if (outcomes !== 1) begin
        fail($sformatf("%0d outcomes after the first pass, expected the jal's UNPREDICTED", outcomes));
    end

    mark = cycle;
    redirect(BRANCH_INTERRUPT, 32'h100);
    idle(1);
    source_enable = 1'b1;
    idle(12);
    source_enable = 1'b0;
    idle(10);
    expect_out(32'h100, mark, index);
    if (out_log[index].lane.predicted_taken !== 1'b1 || out_log[index].lane.predicted_target !== 32'h200 ||
            out_log[index].index !== 0) begin
        fail("second pass: the jal must be predicted taken to 0x200 in lane 0");
    end
    jump_prediction = out_log[index].lane.prediction;
    if (find_out(32'h104, mark) >= 0 && out_log[find_out(32'h104, mark)].cycle === out_log[index].cycle) begin
        fail("second pass: 0x104 left in the taken jal's group");
    end
    expect_out(32'h200, mark, index);
    if (out_log[index].lane.prediction !== jump_prediction + 1'b1) begin
        fail($sformatf("the target has prediction %0d after a jal with %0d", out_log[index].lane.prediction,
            jump_prediction));
    end
    if (taken_predictions !== 1) begin
        fail($sformatf("%0d taken predictions, expected 1", taken_predictions));
    end

    decode_mode = 2;
    decode_percent = 50;
    for (int attempt = 0; attempt < 40 && blocked_drops == 0; attempt++) begin
        redirect(BRANCH_INTERRUPT, 32'h100);
        idle(1);
        source_enable = 1'b1;
        idle(10);
        source_enable = 1'b0;
        idle(8);
    end
    if (CAPACITY == 1) begin
        $display("SKIP fetch2_tb prediction: a drop while decode is blocked, which a one-line buffer never holds");
    end
    else if (blocked_drops === 0) begin
        fail("no line of an older prediction reached the head while decode was blocked");
    end
endtask
