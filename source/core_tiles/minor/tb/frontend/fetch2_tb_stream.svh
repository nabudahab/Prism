// Case stream of fetch2_tb: a stream-changing execute branch empties the
// input buffer and forgets the PC (gem5 fetch2.cc:255-262).
// - With decode blocked and the buffer full of stream-0 lines, a stream
//   change to 0x206 (the upper word's upper half) drops them: no stream-0
//   instruction leaves afterwards, and the first instruction of the stream is
//   the 32-bit addi at 0x206, which straddles into line 0x208.
// - While the decoder holds the first half of the addi at 0x306 and line
//   0x308 is still being fetched, a stream change to 0x400 discards the held
//   half: 0x306 never leaves, and the next instruction is 0x400.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch2_tb
task automatic case_stream();
    int mark;
    int index;
    int first;

    reset_case("stream");
    org(32'h200);
    put16(rvc_li(8, 1));
    put16(rvc_li(9, 2));
    put16(rvc_li(10, 3));
    put32(rv_addi(1, 1, 7));
    org(32'h300);
    put16(rvc_li(8, 1));
    put16(rvc_li(9, 2));
    put16(rvc_li(10, 3));
    put32(rv_addi(2, 2, 9));

    decode_mode = 1;
    start_source(32'h100);
    idle(SPACING * CAPACITY + 8);
    if (reserves !== CAPACITY) begin
        fail($sformatf("%0d reservations with decode blocked", reserves));
    end
    mark = cycle + 1;
    redirect(BRANCH_INTERRUPT, 32'h206);
    idle(2);
    decode_mode = 0;
    idle(12);
    source_enable = 1'b0;
    idle(8);
    foreach (out_log[entry]) begin
        if (out_log[entry].lane.stream === '0) begin
            fail($sformatf("stream-0 instruction %h left after the stream change", out_log[entry].lane.pc));
        end
    end
    expect_out(32'h206, mark, index);
    if (index !== 0 || out_log[index].lane.instruction !== rv_addi(1, 1, 7)) begin
        fail("the new stream must start with the addi at 0x206");
    end

    source_latencies.push_back(0);
    source_latencies.push_back(12);
    mark = cycle;
    redirect(BRANCH_INTERRUPT, 32'h300);
    idle(1);
    source_enable = 1'b1;
    idle(2);
    source_enable = 1'b0;
    idle(5);
    expect_arrival(32'h300, mark, first);
    if (find_arrival(32'h308, mark) >= 0) begin
        fail("the fixture expects line 0x308 still in flight");
    end
    expect_order(32'h304, mark, first + 1, 2, "instruction before the held half");
    mark = cycle;
    redirect(BRANCH_INTERRUPT, 32'h400);
    idle(1);
    source_enable = 1'b1;
    idle(10);
    source_enable = 1'b0;
    idle(20);
    if (find_out(32'h306, 0) >= 0) begin
        fail("the half-held instruction at 0x306 left after the stream change");
    end
    expect_out(32'h400, mark, index);
    if (index !== find_out(32'h304, 0) + 1) begin
        fail("the first instruction after 0x304 must be 0x400");
    end
endtask
