`ifndef RETIREMENT_REPORTER_SV
`define RETIREMENT_REPORTER_SV
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "pipeline_pkg.vh"
`include "trap_causes_pkg.vh"
`include "datapath_report_if.vh"

// Publishes execute's commit records on report (datapath_report_if.vh), one
// lane per record, on clk with asynchronous active-low n_rst, which clears
// the report and restarts order numbering at zero. Records are published in
// builds without SYNTHESIS; a build that defines it ties every lane to zero.
// commits holds the records of one cycle in program order, lane 0 oldest.
// The records of cycle c are published from the rising edge that ends c
// until the next edge, in the same lanes, with order numbers contiguous
// across lanes and cycles. LANES, 1 or more, is the number of records a cycle
// can hold; report needs at least LANES lanes, and its lanes from LANES up stay clear.
// A halt record is the last one published until reset.
// Each record is normalized to datapath_report_pkg's rules: rd fields only
// for a nonzero destination, memory bytes only inside their masks, and a
// trap record carries only pc (the written mepc), instruction, pc_after and
// cause, with encoding zero for an interrupt or an instruction access fault.
module retirement_reporter #(
    parameter int LANES = core_uarch_pkg::COMMIT_LIMIT
) (
    input  logic clk,
    input  logic n_rst,
    input  pipeline_pkg::commit_record_t [LANES-1:0] commits,
    datapath_report_if.producer report
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import datapath_report_pkg::*;

    if (LANES < 1) begin : invalid_lanes
        $fatal(1, "retirement_reporter: LANES (%0d) must be at least 1", LANES);
    end

`ifdef PRISM_RETIREMENT_RECORDS
    // A narrower report would drop the records of the lanes it lacks.
    initial begin
        if ($size(report.retired) < LANES) begin
            $fatal(1, "report has %0d lanes; the reporter publishes LANES=%0d records per cycle",
                $size(report.retired), LANES);
        end
    end

    retirement_t [LANES-1:0] published;
    logic [63:0] next_order;
    logic stopped; // a halt record was published

    function automatic word_t byte_mask(input logic [3:0] lanes);
        word_t mask;
        for (int index = 0; index < 4; index++) begin
            mask[8*index +: 8] = {8{lanes[index]}};
        end
        return mask;
    endfunction

    function automatic retirement_t normalize(input commit_record_t commit, input logic [63:0] order);
        retirement_t entry;
        entry = '0;
        entry.valid = 1'b1;
        entry.order = order;
        entry.instruction = commit.instruction;
        entry.pc_after = commit.pc_after;
        if (commit.trap) begin
            entry.pc = {commit.pc[31:PC_ZERO_BITS], PC_ZERO_BITS'(0)};
            entry.trap = 1'b1;
            entry.cause = commit.cause;
            if (commit.cause[31] || commit.cause == trap_causes_pkg::INSTRUCTION_ACCESS_FAULT) begin
                entry.instruction = '0;
            end
        end
        else begin
            entry.pc = commit.pc;
            entry.halt = commit.halt;
            if (commit.write_rd && commit.rd != '0) begin
                entry.rd_write = 1'b1;
                entry.rd = commit.rd;
                entry.rd_value = commit.rd_value;
            end
            if (commit.memory) begin
                entry.memory_completed = 1'b1;
                entry.memory_address = commit.memory_address;
                entry.read_mask = commit.read_mask;
                entry.write_mask = commit.write_mask;
                entry.read_value = commit.read_value & byte_mask(commit.read_mask);
                entry.write_value = commit.write_value & byte_mask(commit.write_mask);
            end
        end
        return entry;
    endfunction

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            published <= '0;
            next_order <= '0;
            stopped <= 1'b0;
        end
        else begin
            logic [63:0] order;
            logic halted;
            order = next_order;
            halted = stopped;
            for (int lane = 0; lane < LANES; lane++) begin
                if (commits[lane].valid && !halted) begin
                    published[lane] <= normalize(commits[lane], order);
                    order = order + 64'd1;
                    halted = commits[lane].halt && !commits[lane].trap;
                end
                else begin
                    published[lane] <= '0;
                end
            end
            next_order <= order;
            stopped <= halted;
        end
    end

    always_comb begin
        report.retired = '0;
        for (int lane = 0; lane < LANES; lane++) begin
            report.retired[lane] = published[lane];
        end
    end
`else
    assign report.retired = '0;
`endif
endmodule
`endif // RETIREMENT_REPORTER_SV
