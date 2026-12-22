// Case wrap of fetch2_tb: the prediction number repeats while an instruction
// waits for its stream change. The csrw at 0x100 leaves with number n, and the
// jump to itself behind it is predicted taken distance times. The csrw then
// changes the stream to 0x200 with number n, so the source labels the new lines
// with n. The stream's first taken jump ends its group while the line behind it
// is on its way. At a distance of 2**PREDICTION_W - 1 that jump's number is n
// again, and the line must be dropped all the same: gem5's numbers never repeat
// (fetch2.cc:221-232, 276-279, execute.cc:311-318). Every distance from 1 to
// 2**PREDICTION_W + 1 runs from reset, with the two jumps trained first.
// The jump at 0x200 follows (SPACING - 1) full groups, so it leaves one cycle
// before the next line arrives. A one-line buffer has no room for that line:
// nothing is dropped there, which the case reports as SKIP.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch2_tb
task automatic wrap_distance(input int distance);
    int index;
    int mark;
    int waited;
    int predictions_before;
    int drops_before;
    word_t jump;
    branch_t record;

    reset_case($sformatf("wrap distance %0d", distance));
    org(32'h100);
    put32(32'h34001073); // csrw mscratch, x0
    put16(rvc_jump(0, 0));
    org(32'h200);
    for (int parcel = 0; parcel < (SPACING - 1) * LANES; parcel++) begin
        put16(rvc_li(8, 1));
    end
    jump = here;
    put16(rvc_jump(0, 32'h300 - int'(jump)));

    auto_execute = 1'b1;
    start_source(32'h200);
    idle(30);
    redirect(BRANCH_INTERRUPT, 32'h100);
    idle(30);
    source_enable = 1'b0;
    idle(20);
    auto_execute = 1'b0;

    mark = cycle;
    predictions_before = taken_predictions;
    redirect(BRANCH_INTERRUPT, 32'h100);
    source_enable = 1'b1;
    waited = 0;
    while (taken_predictions - predictions_before < distance) begin
        idle(1);
        waited++;
        if (waited > 20 * (distance + 1)) begin
            fail($sformatf("distance %0d: %0d taken predictions behind the csrw", distance,
                taken_predictions - predictions_before));
        end
    end
    // The jump's next copy is at least one cycle away from fetch2.
    decode_mode = 1;
    idle(3);
    if (taken_predictions - predictions_before !== distance) begin
        fail($sformatf("distance %0d: the fixture made %0d taken predictions", distance,
            taken_predictions - predictions_before));
    end
    expect_out(32'h100, mark, index);

    execute_stream = execute_stream + 1'b1;
    record = '0;
    record.reason = BRANCH_UNPREDICTED;
    record.new_stream = execute_stream;
    record.new_prediction = out_log[index].lane.prediction;
    record.target = 32'h200;
    record.valid_instruction = 1'b1;
    record.pc = 32'h100;
    record.taken = 1'b1;
    drops_before = drops;
    mark = cycle;
    queue_outcome(record, 0);
    idle(1);
    decode_mode = 0;
    idle(16);
    source_enable = 1'b0;
    idle(8);
    expect_out(jump, mark, index);
    if (out_log[index].lane.predicted_taken !== 1'b1) begin
        fail($sformatf("distance %0d: the jump at %h must be predicted taken", distance, jump));
    end
    if (find_out(32'h208, mark) >= 0) begin
        fail($sformatf("distance %0d: 00000208, behind the taken jump at %h, left fetch2", distance, jump));
    end
    expect_out(32'h300, mark, index);
    if (drops - drops_before !== int'(CAPACITY > 1)) begin
        fail($sformatf("distance %0d: %0d lines behind the taken jump dropped, expected %0d", distance,
            drops - drops_before, int'(CAPACITY > 1)));
    end
endtask

task automatic case_wrap();
    if (CAPACITY == 1) begin
        $display("SKIP fetch2_tb wrap: the dropped line, which a one-line buffer never requests in time");
    end
    for (int distance = 1; distance <= (1 << PREDICTION_W) + 1; distance++) begin
        wrap_distance(distance);
    end
endtask
