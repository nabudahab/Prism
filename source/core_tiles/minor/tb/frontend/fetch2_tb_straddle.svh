// Case straddle of fetch2_tb: a 32-bit instruction at 0x106 starts in line
// 0x100's last parcel; its second half is in line 0x108, whose lookup waits
// three cycles. Fetch2 pops line 0x100 with the decoder holding the first half
// (gem5 Decoder::moreBytes, decoder.cc:90-110; inputIndex reaches the line
// width, fetch2.cc:520-528), sends 0x104 without a successor, and sends
// 0x106 with its full encoding, followed by 0x10a, in the cycle after line
// 0x108 arrives.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch2_tb
task automatic case_straddle();
    localparam int LOOKUP_WAIT = 3; // of line 0x108
    localparam int STARTS = 4; // instructions that start in line 0x100
    int first;
    int second;
    int index;

    reset_case("straddle");
    org(32'h100);
    put16(rvc_li(8, 1));
    put16(rvc_li(9, 2));
    put16(rvc_li(10, 3));
    put32(rv_addi(1, 1, 5));
    put16(rvc_li(11, 6));
    source_latencies.push_back(0);
    source_latencies.push_back(LOOKUP_WAIT);
    start_source(32'h100);
    idle(14);
    source_enable = 1'b0;
    idle(10);
    expect_arrival(32'h100, 0, first);
    expect_arrival(32'h108, 0, second);
    if (second !== first + LOOKUP_WAIT + second_line_gap(STARTS)) begin
        fail($sformatf("line 0x108 arrived in cycle %0d, line 0x100 in %0d; the fixture expects %0d cycles apart",
            second, first, LOOKUP_WAIT + second_line_gap(STARTS)));
    end
    expect_order(32'h100, 0, first + 1, 0, "first group");
    expect_order(32'h104, 0, first + 1, 2, "instruction before the straddling one");
    if (find_out(32'h106, 0) >= 0 && out_log[find_out(32'h106, 0)].cycle <= second) begin
        fail("the straddling instruction left before its second half arrived");
    end
    expect_order(32'h106, 0, second + 1, 0, "straddling instruction");
    expect_order(32'h10a, 0, second + 1, 1, "instruction after the straddling one");
    expect_out(32'h106, 0, index);
    if (out_log[index].lane.instruction !== rv_addi(1, 1, 5) || out_log[index].lane.compressed !== 1'b0) begin
        fail($sformatf("straddling instruction %h", out_log[index].lane.instruction));
    end
endtask
