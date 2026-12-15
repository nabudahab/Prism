// fetch1_tb case redirect, at latency 3 with FETCH1_FETCH_LIMIT requests in
// flight before each event:
//   - an execute redirect to 0x300 discards both requests and the next line
//     starts at 0x300 (fetch1.cc:595-599, 754-762)
//   - a prediction for the current stream to 0x402 does the same with pc
//     0x402 in line 0x400 (fetch1.cc:608-617)
//   - a prediction for the previous stream changes nothing
//   - an execute redirect to 0x600 and a prediction to 0x700 in one cycle:
//     fetch follows execute (fetch1.cc:595-606)
//   - at latency 0, a redirect in the cycle of a hit discards that response
//     in the same cycle (the response is checked after the redirect,
//     fetch1.cc:671-676)
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch1_tb

// Waits until FETCH1_FETCH_LIMIT requests are in flight.
task automatic expect_in_flight(input string what);
    for (int wait_cycles = 0; outstanding != LIMIT; wait_cycles++) begin
        if (wait_cycles === 2 * LIMIT + 8) begin
            fail($sformatf("%s: %0d requests in flight, expected %0d", what, outstanding, LIMIT));
        end
        idle(1);
    end
endtask

task automatic case_redirect();
    int mark;
    int previous;

    reset_case("redirect");
    for (int index = 0; index < 400; index++) begin
        latencies.push_back(3);
    end
    idle(8);

    expect_in_flight("execute redirect");
    mark = cycle;
    previous = discards;
    set_execute(BRANCH_UNPREDICTED, 32'h300, model_prediction);
    idle(4 * LIMIT + 10);
    if (discards - previous !== LIMIT) begin
        fail($sformatf("execute redirect discarded %0d responses", discards - previous));
    end
    expect_next_line(mark, 32'h300, "execute redirect");

    expect_in_flight("prediction");
    mark = cycle;
    previous = discards;
    set_prediction(model_stream, 32'h402);
    idle(4 * LIMIT + 10);
    if (discards - previous !== LIMIT) begin
        fail($sformatf("prediction discarded %0d responses", discards - previous));
    end
    expect_next_line(mark, 32'h402, "prediction");

    expect_in_flight("old-stream prediction");
    mark = cycle;
    previous = discards;
    set_prediction(model_stream - 1, 32'h500);
    idle(4 * LIMIT + 10);
    if (discards !== previous || line_log[first_line(mark + 1)].address === 32'h500) begin
        fail("a prediction for an old stream redirected fetch");
    end

    expect_in_flight("simultaneous redirects");
    mark = cycle;
    set_execute(BRANCH_BAD_TARGET, 32'h600, model_prediction);
    set_prediction(model_stream, 32'h700);
    idle(4 * LIMIT + 10);
    expect_next_line(mark, 32'h600, "execute redirect with a prediction in the same cycle");

    latencies.delete();
    idle(LIMIT + 8);
    while (!line_hit) begin
        idle(1);
    end
    mark = cycle;
    set_execute(BRANCH_INTERRUPT, 32'h7a0, model_prediction);
    #1;
    if (discard !== 1'b1) begin
        fail("the response in the redirect cycle is not discarded");
    end
    idle(LIMIT + 8);
    expect_next_line(mark, 32'h7a0, "redirect in the cycle of a hit");
    $display("fetch1_tb redirect: %0d lines, %0d discards", line_log.size(), discards);
endtask
