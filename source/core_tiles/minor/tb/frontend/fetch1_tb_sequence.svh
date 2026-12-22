// fetch1_tb case sequence: at latency 0 the first line arrives two cycles
// after reset with the reset PC and the next 15 follow one per cycle, or every
// other cycle with a FETCH1_FETCH_LIMIT of 1, each for the following line
// (fetch1.cc:155-170 requests the line of fetchAddr; the module header gives
// the one-cycle hit). At latency 3,
// FETCH1_FETCH_LIMIT requests are in flight and no more
// (fetch1.cc:648, fetch1FetchLimit).
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch1_tb

task automatic case_sequence();
    int start;

    reset_case("sequence");
    start = cycle;
    idle(16 * SPACING + 8);
    if (line_log.size() < 16 || line_log[0].cycle !== start + 2) begin
        fail("the first line does not arrive two cycles after reset");
    end
    for (int index = 0; index < 16; index++) begin
        if (line_log[index].cycle !== line_log[0].cycle + SPACING * index ||
                line_log[index].address !== 32'h100 + 32'(8 * index) ||
                line_log[index].pc !== (index === 0 ? RESET_PC : line_log[index].address)) begin
            fail($sformatf("line %0d: cycle %0d address %h pc %h", index, line_log[index].cycle - start,
                line_log[index].address, line_log[index].pc));
        end
    end
    for (int index = 0; index < 40; index++) begin
        latencies.push_back(3);
    end
    max_outstanding = 0;
    idle(60 + 2 * LIMIT);
    if (max_outstanding !== LIMIT) begin
        fail($sformatf("%0d requests in flight at most at latency 3, expected %0d", max_outstanding, LIMIT));
    end
    $display("fetch1_tb sequence: %0d lines", line_log.size());
endtask
