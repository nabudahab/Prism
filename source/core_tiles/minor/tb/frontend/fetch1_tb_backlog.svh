// fetch1_tb case backlog: requests queued behind a long lookup stay queued
// while every later lookup hits, and a redirect's target waits for them. The
// cycles come from gem5's Fetch1::evaluate (fetch1.cc:648-691): one request
// is made when fewer than FETCH1_FETCH_LIMIT are in flight at the cycle's
// start, then the oldest response alone is taken. At a limit of 4:
//   long lookup ends: 4 in flight, no request, one response: 3 remain
//   each later hit: 3 in flight, one request, one response: 3 remain
//   each cycle without fetch2 credit: no request, one response: one fewer
//   credit returns: the number in flight stays at its lowest value, at least 1
// A redirect with B requests in flight discards them in its first B cycles.
// Its target, requested in the first, is taken in cycle B and is line_out in
// cycle B+1. One trial per number of cycles without credit, 0 to LIMIT-1,
// expects B = LIMIT-1 less those cycles, and at least 1.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch1_tb

task automatic case_backlog();
    int mark;
    int expected;
    int target;

    for (int blocked = 0; blocked < LIMIT; blocked++) begin
        reset_case("backlog");
        required = LIMIT + 4; // the first lookup; the later ones hit at once
        idle(3 * LIMIT + 10);
        fetch2_can_reserve = 1'b0;
        idle(blocked);
        fetch2_can_reserve = 1'b1;
        idle(2 * LIMIT + 4);
        // With a limit of 1, a request is in flight every other cycle.
        while (LIMIT == 1 && outstanding != 0) begin
            idle(1);
        end

        expected = LIMIT - 1 - blocked > 1 ? LIMIT - 1 - blocked : 1;
        if (LIMIT > 1 && outstanding !== expected) begin
            fail($sformatf("%0d cycles without credit: %0d requests in flight on hits, expected %0d", blocked,
                outstanding, expected));
        end
        mark = cycle;
        set_execute(BRANCH_UNPREDICTED, 32'h300, model_prediction);
        idle(LIMIT + 8);
        target = first_line(mark + 1);
        if (target < 0 || line_log[target].pc !== 32'h300 || line_log[target].cycle !== mark + expected + 1) begin
            fail($sformatf("%0d cycles without credit: the target line came %0d cycles after the redirect, expected %0d",
                blocked, target < 0 ? -1 : line_log[target].cycle - mark, expected + 1));
        end
    end
    $display("fetch1_tb backlog: %0d trials", LIMIT);
endtask
