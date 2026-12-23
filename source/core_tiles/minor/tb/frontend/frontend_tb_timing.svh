// frontend_tb case timing: sequential refill delivers DECODE_WIDTH
// instructions per cycle for 32-bit and for 16-bit code, as far as the lines
// arrive in time (line_period); a ten-iteration loop learns its branch (two
// unpredicted, seven correct, one bad prediction) with the redirect and
// predicted-taken latencies checked; the same loop with the wrong-path line
// 0x10 still waiting in the cycle fetch1 sees the prediction has its predicted
// target leave fetch2 4 cycles after the branch. That run needs room for two
// lines at most: with more, the requests queued behind the slow line add up,
// which case backlog checks.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb

// Cycles per line of sequential code that fetch2 uses up in groups cycles. A
// line arrives two cycles after its request. With one buffer slot the request
// waits for the cycle in which fetch2 takes the line's last group; with more,
// a FETCH1_FETCH_LIMIT of 1 allows a request every other cycle.
function automatic int line_period(input int groups);
    if (FETCH2_INPUT_BUFFER == 1) begin
        return groups + 1;
    end
    return groups > SPACING ? groups : SPACING;
endfunction

// The first count instructions, per_line in each line, reach execute as fast
// as fetch2 takes them from their lines and decode passes EXECUTE_INPUT_WIDTH
// of them per cycle.
task automatic check_rate(input int count, input int per_line);
    int period;
    int expected [$];

    period = line_period((per_line + DECODE_WIDTH - 1) / DECODE_WIDTH);
    for (int index = 0; index < count; index++) begin
        expected.push_back(arrival_log[0].cycle + period * (index / per_line) + (index % per_line) / DECODE_WIDTH);
        if (index >= EXECUTE_INPUT_WIDTH && expected[index] <= expected[index - EXECUTE_INPUT_WIDTH]) begin
            expected[index] = expected[index - EXECUTE_INPUT_WIDTH] + 1;
        end
        if (arrival_log[index].cycle !== expected[index]) begin
            fail($sformatf("instruction %0d at %h arrived in cycle %0d, expected %0d", index, arrival_log[index].pc,
                arrival_log[index].cycle, expected[index]));
        end
    end
endtask

task automatic case_timing();
    reset_case("timing sequential 32-bit", 1'b1);
    org(32'h0);
    for (int index = 0; index < 16; index++) begin
        put32(rv_addi(1, 1, 1)); // addi x1, x1, 1
    end
    done_pc = here;
    put32(rv_addi(0, 0, 0)); // 0x040 done: nop
    run_case();
    check_rate(16, 2);
    expect_register(1, 16);

    reset_case("timing sequential 16-bit", 1'b1);
    org(32'h0);
    for (int index = 0; index < 16; index++) begin
        put16(rvc_addi(1, 1)); // c.addi x1, 1
    end
    done_pc = here;
    put16(rvc_addi(0, 0)); // 0x020 done: c.nop
    run_case();
    check_rate(16, 4);
    expect_register(1, 16);

    reset_case("timing loop", 1'b1);
    load_loop();
    run_case();
    expect_outcomes(32'h00c, 2, 7, 1, 0);

    if (ROOM > 2) begin
        return;
    end
    reset_case("timing loop with a slow wrong-path line", 1'b1);
    load_loop();
    slow_line = 32'h010;
    slow_wait = DECODE_WIDTH > 1 ? 1 : 2; // one lane predicts the branch, second in its line, a cycle later
    taken_gap = 4;
    redirect_timing = 1'b0;
    run_case();
    expect_outcomes(32'h00c, 2, 7, 1, 0);
endtask
