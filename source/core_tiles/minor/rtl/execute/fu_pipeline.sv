`ifndef FU_PIPELINE_SV
`define FU_PIPELINE_SV
`include "pipeline_pkg.vh"

// Timing model of one functional unit: gem5's FUPipeline, a
// SelfStallingPipeline of OP_LAT slots that carries only in-flight tags.
// A tag pushed in cycle T reaches the front at the start of cycle T+OP_LAT.
// While the front holds a tag the unit is stalled: no slot moves and issue
// may not push. Commit drives complete in the cycle it finishes the front
// instruction (commit, discard or transfer to the memory unit); the front
// then leaves at that cycle's edge and the unit accepts a push in the same
// cycle. ISSUE_LAT (gem5 issueLat) is the number of cycles from a push to
// the next push; cycles in which the unit stays stalled do not count.
// The caller pushes only while insert_ready and (!stalled || complete).
// clk rising edge; n_rst asynchronous, active low.
module fu_pipeline #(
    parameter int OP_LAT = 1,
    parameter int ISSUE_LAT = 1
) (
    input logic clk,
    input logic n_rst,
    input logic push,
    input pipeline_pkg::tag_t push_tag,
    input logic complete,
    output logic stalled, // the front holds an instruction
    output pipeline_pkg::tag_t front_tag,
    output pipeline_pkg::tag_t next_front_tag, // tag entering front_tag if advance
    output logic insert_ready // gem5 canInsert: issueLat has elapsed
);
    import pipeline_pkg::*;

    localparam int WAIT_W = ISSUE_LAT > 1 ? $clog2(ISSUE_LAT) : 1;

    // Slot OP_LAT-1 is the front.
    logic [OP_LAT-1:0] slot_valid;
    tag_t [OP_LAT-1:0] slot_tag;
    logic [WAIT_W-1:0] insert_wait; // cycles until the next push may happen
    logic advance;

    if (OP_LAT < 1 || ISSUE_LAT < 1) begin : invalid_latency
        $error("fu_pipeline needs OP_LAT >= 1 and ISSUE_LAT >= 1");
    end

    assign stalled = slot_valid[OP_LAT-1];
    assign front_tag = slot_tag[OP_LAT-1];
    assign next_front_tag = (OP_LAT > 1) ? slot_tag[(OP_LAT > 1) ? (OP_LAT - 2) : 0] : push_tag;
    assign insert_ready = insert_wait == '0;
    // gem5 advance(): a stalled pipe keeps every slot, bubbles included.
    assign advance = !stalled || complete;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            slot_valid <= '0;
            slot_tag <= '0;
        end
        else if (advance) begin
            for (int slot = OP_LAT - 1; slot > 0; slot--) begin
                slot_valid[slot] <= slot_valid[slot - 1];
                slot_tag[slot] <= slot_tag[slot - 1];
            end
            slot_valid[0] <= push;
            slot_tag[0] <= push_tag;
        end
    end

    // gem5 sets nextInsertCycle = now + issueLat on a push and moves it one
    // cycle later for every cycle the pipe stays stalled.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            insert_wait <= '0;
        end
        else if (push) begin
            insert_wait <= WAIT_W'(ISSUE_LAT - 1);
        end
        else if (advance && insert_wait != '0) begin
            insert_wait <= insert_wait - 1'b1;
        end
    end

`ifndef SYNTHESIS
    always @(posedge clk or negedge n_rst) begin
        if (n_rst && push && (!advance || !insert_ready)) begin
            $fatal(1, "fu_pipeline: push into a stalled or issue-latency-blocked unit");
        end
    end
`endif
endmodule
`endif // FU_PIPELINE_SV
