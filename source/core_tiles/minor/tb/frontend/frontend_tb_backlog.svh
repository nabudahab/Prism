// frontend_tb case backlog: a loop whose first line takes long. While it
// waits, fetch1 fills its requests up to FETCH1_FETCH_LIMIT and fetch2's
// FETCH2_INPUT_BUFFER, the smaller deciding. In gem5 (fetch1.cc:648-691) each
// later cycle makes one request and takes one response, so one fewer than that
// number, at least 1, stays in flight for as long as every line hits and
// fetch2 uses up one line per cycle. Each of them holds a redirect's target
// back one cycle: with B in flight the target leaves fetch2 B+2 cycles after
// the redirect reaches fetch1, for a stream change and for a predicted-taken
// branch alike. 4 and 4 give B = 3 and 5 cycles; 2 and 2 give B = 1 and the 3
// cycles of case timing.
// Memory beyond the loop holds 32-bit instructions, two per line, so the
// wrong path moves at a line per cycle only with a DECODE_WIDTH and an
// EXECUTE_INPUT_WIDTH of 2; SKIP otherwise.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb

task automatic case_backlog();
    if (DECODE_WIDTH < 2 || EXECUTE_INPUT_WIDTH < 2) begin
        $display("SKIP frontend_tb backlog: a line per cycle needs a DECODE_WIDTH and an EXECUTE_INPUT_WIDTH of 2");
        return;
    end
    reset_case("backlog", 1'b1);
    org(32'h0);
    for (int index = 0; index < PROGRAM_BYTES / 4; index++) begin
        put32(rv_addi(0, 0, 0));
    end
    load_loop();
    slow_line = 32'h000;
    slow_wait = LIMIT + 8;
    taken_gap = ROOM > 2 ? ROOM + 1 : 3;
    redirect_gap = taken_gap;
    run_case();
    expect_outcomes(32'h00c, 2, 7, 1, 0);
endtask
