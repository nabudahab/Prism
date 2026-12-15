`ifndef FRONTEND
`define FRONTEND
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "pipeline_pkg.vh"
`include "fetch1.sv"
`include "fetch2.sv"
`include "decode.sv"

// Minor's front end: gem5 MinorCPU's Fetch1, Fetch2 and Decode stages and
// their latches, delivering micro-ops to execute in the cycle gem5 would.
// fetch1 owns the line port, fetch2 the branch predictor, and decode RVC
// expansion and micro-op fields.
//
// Line port: line_request and line_address come from registers and hold
// until line_hit; line_hit, line_fault and line_data answer combinationally
// in the lookup cycle, which matches gem5 with a one-cycle instruction-cache
// hit. Requests are looked up one at a time in order.
//
// execute_branch is execute's registered branch record (gem5's eToF1 input).
// BRANCH_DELAY-1 further registers here give gem5's executeBranchDelay;
// fetch1 and fetch2 both read the delayed record. group_out is registered
// (gem5's dToE latch) and holds a group for one cycle. execute_can_reserve
// is combinational and decides in the same cycle whether decode sends; the
// free slots it releases ripple back through decode and fetch2 to fetch1's
// fetch decision as gem5's reservations do (stages evaluate execute first).
// Each stage computes its next state for both values of its late input,
// which only selects, so the chain adds a few multiplexers per stage.
// hold_fetch stops new line requests; fetch_idle reports that none is in
// flight. n_rst is asynchronous and active low and resets every stage; fetching
// then starts at RESET_PC.
module frontend #(
    parameter riscv_pkg::word_t RESET_PC = 32'h0
) (
    input  logic clk,
    input  logic n_rst,
    output logic line_request,
    output riscv_pkg::word_t line_address, // multiple of FETCH1_LINE_BYTES
    input  logic line_hit,
    input  logic line_fault, // with line_hit: instruction access fault for the line
    input  logic [pipeline_pkg::LINE_BITS-1:0] line_data, // meaningful with line_hit
    input  pipeline_pkg::branch_t execute_branch,
    input  logic execute_can_reserve,
    output pipeline_pkg::uop_group_t group_out,
    input  logic hold_fetch,
    output logic fetch_idle
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    if (!in_range(BRANCH_DELAY, 1, COUNT_MOST)) begin : invalid_branch_delay
        $fatal(1, "BRANCH_DELAY (%0d) must be from 1 to %0d", BRANCH_DELAY, COUNT_MOST);
    end

    branch_t delayed_branch; // execute's branch after BRANCH_DELAY registers

    if (BRANCH_DELAY == 1) begin : direct_branch
        assign delayed_branch = execute_branch;
    end
    else begin : branch_registers
        branch_t [BRANCH_DELAY-2:0] stages;

        always_ff @(posedge clk, negedge n_rst) begin
            if (!n_rst) begin
                stages <= '0;
            end
            else begin
                stages[0] <= execute_branch;
                for (int stage = 1; stage < BRANCH_DELAY - 1; stage++) begin
                    stages[stage] <= stages[stage - 1];
                end
            end
        end
        assign delayed_branch = stages[BRANCH_DELAY-2];
    end

    fetch_line_t line;
    branch_t prediction;
    logic fetch1_reserve;
    logic fetch1_discard;
    logic fetch2_can_reserve;
    logic fetch2_reserve;
    logic decode_can_reserve;
    fetched_group_t fetched;

    fetch1 #(.RESET_PC(RESET_PC)) fetch1_stage(
        .clk(clk),
        .n_rst(n_rst),
        .line_request(line_request),
        .line_address(line_address),
        .line_hit(line_hit),
        .line_fault(line_fault),
        .line_data(line_data),
        .execute_branch(delayed_branch),
        .prediction(prediction),
        .fetch2_can_reserve(fetch2_can_reserve),
        .reserve(fetch1_reserve),
        .discard(fetch1_discard),
        .line_out(line),
        .hold_fetch(hold_fetch),
        .fetch_idle(fetch_idle)
    );

    fetch2 fetch2_stage(
        .clk(clk),
        .n_rst(n_rst),
        .line_in(line),
        .execute_branch(delayed_branch),
        .decode_can_reserve(decode_can_reserve),
        .fetch1_reserve(fetch1_reserve),
        .fetch1_discard(fetch1_discard),
        .can_reserve(fetch2_can_reserve),
        .decode_reserve(fetch2_reserve),
        .group_out(fetched),
        .prediction_out(prediction)
    );

    decode decode_stage(
        .clk(clk),
        .n_rst(n_rst),
        .group_in(fetched),
        .fetch2_reserve(fetch2_reserve),
        .execute_can_reserve(execute_can_reserve),
        .can_reserve(decode_can_reserve),
        .group_out(group_out)
    );
endmodule
`endif // FRONTEND
