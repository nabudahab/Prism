// frontend_tb case hold: bne at 0x004 is taken to 0x040, unpredicted. On
// the wrong path, the 32-bit instruction at 0x00e ends in line 0x010, whose
// lookup waits 40 cycles longer than the branch takes. hold_fetch rises once
// fetch1 requests that line; the stream change reaches fetch1 while the lookup
// waits and fetch2 holds the instruction's first half. The stale lines then
// complete and are dropped, fetch_idle rises while hold_fetch is high, and
// after hold_fetch falls the new stream starts at 0x040.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb

function automatic logic fetched_pc(input word_t pc);
    foreach (fetch2_log[index]) begin
        if (fetch2_log[index].pc === pc) begin
            return 1'b1;
        end
    end
    return 1'b0;
endfunction

task automatic case_hold();
    int waited;

    reset_case("hold", 1'b1);
    org(32'h0);
    put32(rv_addi(5, 0, 1)); // 0x000 addi x5, x0, 1
    put32(rv_branch(3'b001, 5, 0, 32'h040 - 32'h004)); // 0x004 bne x5, x0, 0x040
    put32(rv_addi(6, 6, 1)); // 0x008 addi x6, x6, 1
    put16(rvc_addi(6, 1)); // 0x00c c.addi x6, 1
    put32(rv_addi(6, 6, 1)); // 0x00e addi x6, x6, 1
    org(32'h040);
    put32(rv_addi(7, 0, 5)); // 0x040 addi x7, x0, 5
    done_pc = here;
    put32(rv_addi(0, 0, 0)); // 0x044 done: nop
    slow_line = 32'h010;
    slow_wait = 40 + RESOLVE;
    redirect_timing = 1'b0;
    start_run();
    waited = 0;
    while (!(line_request && line_address == slow_line)) begin
        @(negedge clk);
        waited++;
        if (waited > 20) begin
            fail("line 0x010 never requested");
        end
    end
    hold_forced = 1'b1;
    waited = 0;
    while (!stream_change) begin
        @(negedge clk);
        waited++;
        if (waited > 30 + RESOLVE) begin
            fail("the stream change never reached fetch1");
        end
    end
    if (line_request !== 1'b1 || line_address !== slow_line) begin
        fail("the lookup of line 0x010 is not waiting when the stream change arrives");
    end
    if (!fetched_pc(32'h00c) || fetched_pc(32'h00e)) begin
        fail("fetch2 does not hold the first half of 0x00e when the stream change arrives");
    end
    waited = 0;
    while (line_request) begin
        @(negedge clk);
        waited++;
        if (waited > 60 + RESOLVE) begin
            fail("the stale lookups never completed");
        end
    end
    repeat (2) @(negedge clk);
    if (fetch_idle !== 1'b1 || line_request !== 1'b0) begin
        fail("fetch1 requests a line under hold_fetch after the stale lines drained");
    end
    hold_forced = 1'b0;
    finish_run();
    expect_register(6, 0);
    expect_register(7, 5);
endtask
