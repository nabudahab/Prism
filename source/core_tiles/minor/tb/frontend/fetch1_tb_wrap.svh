// fetch1_tb case wrap: one request is held in the line port for 200 cycles
// under hold_fetch while 16 execute redirects bring the STREAM_W-bit stream
// number back to the request's; the response must still be discarded, as
// gem5's unbounded sequence numbers would (fetch1.cc:754-762). A second held
// request outlives 16 predictions, which wrap the prediction number.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch1_tb

task automatic wait_drained(input string what);
    int waited_cycles;

    waited_cycles = 0;
    while (outstanding != 0) begin
        idle(1);
        waited_cycles++;
        if (waited_cycles > 400) begin
            fail($sformatf("%s: the held request never completed", what));
        end
    end
endtask

task automatic case_wrap();
    int previous;
    int mark;
    int stream_start;
    int prediction_start;

    reset_case("wrap");
    required = 200;
    latencies.push_back(200);
    stream_start = model_stream;
    idle(1);
    hold_fetch = 1'b1;
    previous = discards;
    for (int index = 0; index < (1 << STREAM_W); index++) begin
        set_execute(BRANCH_INTERRUPT, 32'h300, model_prediction);
        idle(1);
    end
    if (stream_t'(model_stream) !== stream_t'(stream_start)) begin
        fail("the stream number did not wrap");
    end
    wait_drained("stream wrap");
    if (discards !== previous + 1) begin
        fail("a request outliving 2^STREAM_W execute redirects was not discarded");
    end

    hold_fetch = 1'b0;
    prediction_start = model_prediction;
    idle(1);
    hold_fetch = 1'b1;
    previous = discards;
    for (int index = 0; index < (1 << PREDICTION_W); index++) begin
        set_prediction(model_stream, 32'h400);
        idle(1);
    end
    if (prediction_t'(model_prediction) !== prediction_t'(prediction_start)) begin
        fail("the prediction number did not wrap");
    end
    wait_drained("prediction wrap");
    if (discards !== previous + 1) begin
        fail("a request outliving 2^PREDICTION_W predictions was not discarded");
    end
    mark = cycle;
    hold_fetch = 1'b0;
    idle(6);
    expect_next_line(mark, 32'h400, "resume after the prediction wrap");
    $display("fetch1_tb wrap: %0d discards", discards);
endtask
