// Case extract of fetch2_tb: fetch2 extracts from the line it receives in the
// same cycle (gem5 Fetch2 reads its input buffer's tail, fetch2.cc:242-246),
// so a line's first group leaves in the cycle after it arrives, and packs
// DECODE_WIDTH instructions per group across lines (fetch2.cc:300-330). The
// second line starts a group of its own when the first one is used up before
// it arrives: with a FETCH1_FETCH_LIMIT of 1 and two lanes, and always with a
// one-line buffer. second_line_gap gives its arrival.
// Line 0x100 holds c.li, c.li and a 32-bit addi; line 0x108 four c.li.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch2_tb
task automatic case_extract();
    localparam int STARTS = 3; // instructions in the first line
    // The second line's instructions follow the first line's without a gap.
    localparam bit CONTINUES = CAPACITY > 1 && (SPACING == 1 || LANES == 1);
    int first;
    int second;
    int base; // cycle and position of the second line's first instruction
    int position;

    reset_case("extract");
    org(32'h100);
    put16(rvc_li(8, 1));
    put16(rvc_li(9, 2));
    put32(rv_addi(1, 1, 3));
    repeat (4) begin
        put16(rvc_li(10, 4));
    end
    start_source(32'h100);
    idle(12);
    source_enable = 1'b0;
    idle(8);
    expect_arrival(32'h100, 0, first);
    expect_arrival(32'h108, 0, second);
    if (second !== first + second_line_gap(STARTS)) begin
        fail($sformatf("line 0x108 arrived in cycle %0d, line 0x100 in %0d; expected %0d cycles apart", second, first,
            second_line_gap(STARTS)));
    end
    base = CONTINUES ? first + 1 : second + 1;
    position = CONTINUES ? STARTS : 0;
    expect_order(32'h100, 0, first + 1, 0, "first instruction of a line");
    expect_order(32'h102, 0, first + 1, 1, "second instruction of a line");
    expect_order(32'h104, 0, first + 1, 2, "32-bit instruction ending a line");
    expect_order(32'h108, 0, base, position, "first instruction of the next line");
    expect_order(32'h10a, 0, base, position + 1, "second instruction of the next line");
    expect_order(32'h10c, 0, base, position + 2, "third instruction of the next line");
    expect_order(32'h10e, 0, base, position + 3, "last instruction of the next line");
endtask
