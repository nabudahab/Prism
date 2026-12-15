`timescale 1ns/1ps
`include "pipeline_pkg.vh"
`include "datapath_report_if.vh"

// retirement_reporter driven by bench commit records, in one trial for each
// supported number of records per cycle (LANES below), each running every
// case. A case runs in its own retirement_reporter_tb_fixture instance, with
// its own DUT, 10 ns clock, reset and a report with one lane more than LANES:
//   counts (retirement_reporter_tb_counts.svh): cycles of 0 to LANES records
//   fields (retirement_reporter_tb_fields.svh): normalized record fields
//   halt (retirement_reporter_tb_halt.svh): a halt record, then reset
//   successive (retirement_reporter_tb_successive.svh): a store, an interrupt
//     and a halt in successive cycles
// Every case checks that records are published on the edge after their commit
// cycle, in lane order with contiguous order numbers, and that the lanes
// without a record, the extra lane among them, stay clear.
// Run: make sim source/core_tiles/minor/core.toml BENCH=retirement_reporter_tb
module retirement_reporter_tb;
    localparam int TRIALS = 2;
    localparam int LANES[TRIALS] = '{1, 2};

    logic [TRIALS-1:0] done;

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        retirement_reporter_tb_fixture #(.CASE("counts"), .LANES(LANES[trial])) counts ();
        retirement_reporter_tb_fixture #(.CASE("fields"), .LANES(LANES[trial])) fields ();
        retirement_reporter_tb_fixture #(.CASE("halt"), .LANES(LANES[trial])) halt ();
        retirement_reporter_tb_fixture #(.CASE("successive"), .LANES(LANES[trial])) successive ();

        assign done[trial] = counts.done && fields.done && halt.done && successive.done;
    end

    initial begin
        wait (&done);
        $display("PASS retirement_reporter_tb");
        $finish;
    end

    initial begin
        #1000000;
        $fatal(1, "retirement_reporter_tb: timeout");
    end
endmodule

// One case of one trial: the DUT, the record builders, the lane checks and the
// case file CASE names.
module retirement_reporter_tb_fixture #(
    parameter string CASE = "", // the case file this instance runs
    parameter int LANES = 1
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import datapath_report_pkg::*;

    localparam int REPORT_LANES = LANES + 1;
    localparam int SECOND_LANE = LANES > 1 ? 1 : 0; // lane of the second of two consecutive records

    logic clk = 1'b0;
    logic n_rst = 1'b0;
    logic done = 1'b0;
    always #5 clk = !clk;

    commit_record_t [LANES-1:0] commits = '0;
    datapath_report_if #(.LANES(REPORT_LANES)) report();

    retirement_reporter #(.LANES(LANES)) dut (
        .clk(clk),
        .n_rst(n_rst),
        .commits(commits),
        .report(report)
    );

    logic [63:0] expected_order;

    task automatic fail(input string what);
        $fatal(1, "retirement_reporter_tb LANES=%0d %s case: %s", LANES, CASE, what);
    endtask

    // Releases reset with no record committed.
    task automatic start_case();
        @(posedge clk);
        #1;
        n_rst = 1'b1;
        expected_order = 0;
        expect_clear_from(0);
    endtask

    task automatic finish_case();
        $display("retirement_reporter_tb LANES=%0d %s: %0d records", LANES, CASE, expected_order);
        done = 1'b1;
    endtask

    // Commits change 1 ns after a rising edge; the report of that cycle is
    // checked 1 ns after the next edge.
    task automatic publish();
        @(posedge clk);
        #1;
        commits = '0;
    endtask

    function automatic commit_record_t instruction_at(input word_t pc);
        commit_record_t record;
        record = '0;
        record.valid = 1'b1;
        record.pc = pc;
        record.instruction = 32'h0010_0093; // addi x1, x0, 1
        record.pc_after = pc + 32'd4;
        record.write_rd = 1'b1;
        record.rd = 5'd1;
        record.rd_value = 32'd1;
        return record;
    endfunction

    task automatic expect_lane(input int lane, input word_t pc);
        if (!report.retired[lane].valid || report.retired[lane].order !== expected_order ||
            report.retired[lane].pc !== pc) begin
            fail($sformatf("lane %0d: valid %b order %0d pc %08h, expected order %0d pc %08h", lane,
                report.retired[lane].valid, report.retired[lane].order, report.retired[lane].pc,
                expected_order, pc));
        end
        expected_order++;
    endtask

    task automatic expect_clear_from(input int first_lane);
        for (int lane = first_lane; lane < REPORT_LANES; lane++) begin
            if (report.retired[lane] !== '0) begin
                fail($sformatf("lane %0d is not clear", lane));
            end
        end
    endtask

    retirement_t first_entry;
    retirement_t second_entry;

    // Publishes two consecutive records, the first older, into first_entry
    // and second_entry: in one cycle, or in two with one commit lane.
    task automatic publish_pair(input commit_record_t first, input commit_record_t second, input word_t first_pc,
        input word_t second_pc);
        commits[0] = first;
        if (SECOND_LANE != 0) begin
            commits[SECOND_LANE] = second;
        end
        publish();
        first_entry = report.retired[0];
        expect_lane(0, first_pc);
        if (SECOND_LANE == 0) begin
            expect_clear_from(1);
            commits[0] = second;
            publish();
        end
        second_entry = report.retired[SECOND_LANE];
        expect_lane(SECOND_LANE, second_pc);
        expect_clear_from(SECOND_LANE + 1);
    endtask

    // A halfword store with data in the bytes outside its mask.
    function automatic commit_record_t store_at(input word_t pc);
        commit_record_t record;
        record = instruction_at(pc);
        record.instruction = 32'h0021_1123; // sh x2, 2(x2)
        record.write_rd = 1'b0;
        record.memory = 1'b1;
        record.memory_address = 32'h8000_0006;
        record.write_mask = 4'b1100;
        record.write_value = 32'hBEEF_DEAD;
        record.read_value = 32'h1111_1111;
        return record;
    endfunction

    task automatic check_store(input retirement_t entry, input word_t pc);
        if (!entry.memory_completed || entry.memory_address !== 32'h8000_0006 || entry.write_mask !== 4'b1100 ||
            entry.write_value !== 32'hBEEF_0000 || entry.read_mask !== '0 || entry.read_value !== '0 ||
            entry.rd_write || entry.instruction !== 32'h0021_1123 || entry.pc_after !== pc + 32'd4) begin
            fail("store record not normalized");
        end
    endtask

    // A machine external interrupt taken at pc with its handler at 0x400.
    function automatic commit_record_t interrupt_at(input word_t pc);
        commit_record_t record;
        record = instruction_at(pc);
        record.trap = 1'b1;
        record.cause = 32'h8000_000B;
        record.pc_after = 32'h400;
        return record;
    endfunction

    task automatic check_interrupt(input retirement_t entry);
        if (!entry.trap || entry.cause !== 32'h8000_000B || entry.instruction !== '0 || entry.rd_write ||
            entry.memory_completed || entry.pc_after !== 32'h400) begin
            fail("interrupt record not normalized");
        end
    endtask

    function automatic commit_record_t halt_at(input word_t pc);
        commit_record_t record;
        record = instruction_at(pc);
        record.instruction = 32'h1050_0073; // wfi
        record.write_rd = 1'b0;
        record.halt = 1'b1;
        return record;
    endfunction

    function automatic word_t aligned_pc(input word_t pc);
        return pc & ~32'((1 << PC_ZERO_BITS) - 1);
    endfunction

    if (CASE == "counts") begin : counts
        `include "retirement_reporter_tb_counts.svh"
    end
    else if (CASE == "fields") begin : fields
        `include "retirement_reporter_tb_fields.svh"
    end
    else if (CASE == "halt") begin : halt
        `include "retirement_reporter_tb_halt.svh"
    end
    else if (CASE == "successive") begin : successive
        `include "retirement_reporter_tb_successive.svh"
    end
    else begin : unknown_case
        $error("retirement_reporter_tb_fixture: no case file for CASE=%s", CASE);
    end
endmodule
