// fetch1_tb case hold, at latency 5: while hold_fetch is high no request is
// made, the requests in flight complete, then fetch_idle is high and
// line_request low; a request follows in the cycle hold_fetch falls. The
// same holds for fetch2_can_reserve low (fetch1.cc:584-585, 143-147: a
// blocked thread is not scheduled). hold_fetch and fetch_idle are the
// module's contract with the system unit's fence.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch1_tb

task automatic case_hold();
    int previous;

    reset_case("hold");
    for (int index = 0; index < 100; index++) begin
        latencies.push_back(5);
    end
    idle(6);
    hold_fetch = 1'b1;
    previous = reserves;
    idle(6 * LIMIT + 8);
    if (reserves !== previous) begin
        fail("a request was made under hold_fetch");
    end
    if (fetch_idle !== 1'b1 || line_request !== 1'b0) begin
        fail("fetch1 is not idle after its requests drained under hold_fetch");
    end
    hold_fetch = 1'b0;
    idle(1);
    if (reserves !== previous + 1) begin
        fail("no request in the cycle hold_fetch fell");
    end

    idle(6);
    fetch2_can_reserve = 1'b0;
    previous = reserves;
    idle(6 * LIMIT + 8);
    if (reserves !== previous || fetch_idle !== 1'b1) begin
        fail("a request was made without fetch2 credit, or fetch1 did not drain");
    end
    fetch2_can_reserve = 1'b1;
    idle(1);
    if (reserves !== previous + 1) begin
        fail("no request in the cycle fetch2 credit returned");
    end
    idle(10);
    $display("fetch1_tb hold: %0d lines", line_log.size());
endtask
