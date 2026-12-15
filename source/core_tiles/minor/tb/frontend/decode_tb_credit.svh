// Case credit of decode_tb: with execute blocked, fetch2 can reserve exactly
// CAPACITY slots (gem5 Fetch2 sends only after reserving space in
// decode's input buffer). In the cycle decode passes the last lane of the
// head group, the first one execute accepts unless the group has more lanes
// than decode sends, can_reserve is already high, so fetch2 reserves in that
// cycle (gem5's Pipeline::evaluate runs decode before fetch2, pipeline.cc).
// Run: make sim source/core_tiles/minor/core.toml BENCH=decode_tb
task automatic case_credit();
    localparam int HEAD_CYCLES = (IN_LANES + OUT_LANES - 1) / OUT_LANES; // accepted cycles a full group takes
    int popped;
    int found;
    int mark;

    reset_case("credit");
    execute_mode = 1;
    repeat (CAPACITY + 3) begin
        queue_group(IN_LANES, '0, '0);
    end
    idle(CAPACITY + 9);
    if (reserve_cycles.size() !== CAPACITY || send_count !== 3) begin
        fail($sformatf("%0d reservations with execute blocked, expected %0d", reserve_cycles.size(), CAPACITY));
    end
    if (can_reserve !== 1'b0) begin
        fail("can_reserve with a full buffer and execute blocked");
    end
    mark = cycle;
    execute_mode = 0;
    drain_sends("credit");
    idle(HEAD_CYCLES * CAPACITY + 8);
    popped = first_accept(mark) + HEAD_CYCLES - 1;
    found = 0;
    foreach (reserve_cycles[index]) begin
        if (reserve_cycles[index] == popped) begin
            found = 1;
        end
    end
    if (found === 0 || full_releases === 0) begin
        fail($sformatf("no reservation in cycle %0d, when the head group left a full buffer", popped));
    end
endtask
