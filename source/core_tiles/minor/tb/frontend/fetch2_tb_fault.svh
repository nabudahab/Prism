// Case fault of fetch2_tb. A fault line yields one fault instruction at the
// PC and empties the input buffer (gem5 fetch2.cc:340-360 makes the fault
// instruction, 498-505 dumps the input). Its instruction field carries
// mtval, the address of the faulting parcel (fetched_instruction_t):
// - a 32-bit instruction at 0x7fe whose second half lies in the faulting
//   line 0x800: mtval 0x800, after 0x7f8-0x7fc leave normally. It leaves
//   behind them without a gap, or alone in the cycle after line 0x800 arrives
//   when fetch2 has used up line 0x7f8 by then (case extract);
// - the same instruction when line 0x800 arrives four cycles after its first
//   half, which the decoder holds meanwhile;
// - the first line of a stream at 0x808, 0x80c and 0x80e: mtval is the PC.
// The source drives ones as a fault line's data, so that an instruction at
// 0x80e read from it would continue in the next line.
// The source stops requesting after a fault line, but lines already in
// flight still arrive and yield their own fault instructions, as in gem5.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch2_tb
task automatic check_fault(input word_t pc, input word_t mtval, input int from_cycle, input string what);
    int index;

    expect_out(pc, from_cycle, index);
    if (out_log[index].lane.access_fault !== 1'b1 || out_log[index].lane.instruction !== mtval) begin
        fail($sformatf("%s: fault %b mtval %h, expected a fault with mtval %h", what,
            out_log[index].lane.access_fault, out_log[index].lane.instruction, mtval));
    end
endtask

task automatic case_fault();
    int mark;
    int first;
    int second;

    reset_case("fault");
    org(32'h7f8);
    put16(rvc_li(8, 1));
    put16(rvc_li(9, 2));
    put16(rvc_li(10, 3));
    put32(rv_addi(1, 1, 1));
    start_source(32'h7f8);
    idle(16);
    expect_arrival(32'h7f8, 0, first);
    expect_order(32'h7f8, 0, first + 1, 0, "line before the fault");
    expect_order(32'h7fc, 0, first + 1, 2, "instruction before the straddling one");
    if (CAPACITY > 1 && (SPACING == 1 || LANES == 1)) begin
        expect_order(32'h7fe, 0, first + 1, 3, "fault in the straddling instruction's second half");
    end
    else begin
        expect_arrival(32'h800, 0, second);
        expect_order(32'h7fe, 0, second + 1, 0, "fault in the straddling instruction's second half");
    end
    check_fault(32'h7fe, 32'h800, 0, "second half in the faulting line");

    source_latencies.push_back(0);
    source_latencies.push_back(4);
    mark = cycle;
    redirect(BRANCH_INTERRUPT, 32'h7fe);
    idle(16);
    expect_arrival(32'h800, mark, first);
    expect_order(32'h7fe, mark, first + 1, 0, "fault after a held first half");
    check_fault(32'h7fe, 32'h800, mark, "held first half before the faulting line");

    mark = cycle;
    redirect(BRANCH_INTERRUPT, 32'h808);
    idle(16);
    check_fault(32'h808, 32'h808, mark, "fault at a line start");

    mark = cycle;
    redirect(BRANCH_INTERRUPT, 32'h80c);
    idle(16);
    check_fault(32'h80c, 32'h80c, mark, "fault in a line's upper word");

    mark = cycle;
    redirect(BRANCH_INTERRUPT, 32'h80e);
    idle(16);
    check_fault(32'h80e, 32'h80e, mark, "fault at a line's last parcel");
endtask
