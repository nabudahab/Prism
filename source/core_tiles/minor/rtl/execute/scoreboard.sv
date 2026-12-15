`ifndef SCOREBOARD_SV
`define SCOREBOARD_SV
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"

// gem5 Minor Scoreboard for the integer registers: the issue-time timing
// estimate that decides when a micro-op may issue, and each register's
// youngest in-flight writer, which tells execute where an operand comes from.
// It holds no values.
//
// Per register x1..x(REGISTER_COUNT-1): the youngest in-flight writer's tag
// (gem5 writingInst), whether that writer belongs to the current stream, and
// a countdown standing for returnCycle - now. Writers leave the in-flight
// queue in order, so gem5's numResults is nonzero exactly while the youngest
// writer is in flight; with UNPREDICTABLE the youngest unpredictable writer
// stands for numUnpredictableResults in the same way. x0 has no state and
// never blocks.
//
// In-flight micro-ops hold consecutive tags modulo 2**TAG_W from head, so a
// tag names one of them. leaves (late) marks those that leave this cycle:
// clear lane k is tag head+k, and the lanes that leave are a prefix. Within a
// cycle these leave before every query, and an issue lane sees the markups of
// the issue lanes before it, as gem5's commit-then-issue order and in-order
// issue loop do. No output depends on leaves: can_issue is evaluated for
// every number n of leaving lanes, so that issue can be decided per n before
// the number is known, and the source outputs describe the start of the cycle.
// can_issue[n][i] assumes lanes 0..i-1 issue, which holds whenever lane i
// issues.
//
// Issue lanes: the static fields describe the lane's micro-op; issued (late)
// commits its markup. lane_return_lat is gem5's retire time minus now (0 for
// no-cost micro-ops); lane_relative_lat is the srcRegsRelativeLat of the
// lane's unit class. An unpredictable writer has no assumed latency; within
// one configuration either every load is unpredictable or none is.
//
// flush (late, with no lane issued) marks every writer wrong-path: it keeps
// its timing until it leaves but no longer supplies operands.
// clk rising edge; n_rst asynchronous, active low.
module scoreboard #(
    parameter int CLEAR_LANES = 1,
    parameter int ISSUE_LANES = 1,
    parameter bit UNPREDICTABLE = core_uarch_pkg::MEM_EXTRA_ASSUMED_LAT == 0
) (
    input logic clk,
    input logic n_rst,
    input logic flush,
    input pipeline_pkg::tag_t head, // in-flight head at the start of the cycle
    input logic [CLEAR_LANES-1:0] leaves, // a prefix: tag head+k leaves
    input logic [ISSUE_LANES-1:0][1:0] lane_read,
    input riscv_pkg::regidx_t [ISSUE_LANES-1:0][1:0] lane_source,
    input execute_pkg::latency_t [ISSUE_LANES-1:0] lane_relative_lat,
    input logic [ISSUE_LANES-1:0] lane_writes, // marks a destination when issued
    input riscv_pkg::regidx_t [ISSUE_LANES-1:0] lane_rd,
    input execute_pkg::latency_t [ISSUE_LANES-1:0] lane_return_lat,
    input logic [ISSUE_LANES-1:0] lane_unpredictable, // read only with UNPREDICTABLE
    input pipeline_pkg::tag_t [ISSUE_LANES-1:0] lane_tag,
    input logic [ISSUE_LANES-1:0] issued,
    output logic [CLEAR_LANES:0][ISSUE_LANES-1:0] can_issue, // [n]: when n entries leave
    // The source reads a register with a writer in flight at the start of the
    // cycle, or in an earlier lane: source_writer, which may leave this cycle.
    output logic [ISSUE_LANES-1:0][1:0] source_pending,
    // Where each source's value comes from, as of the start of the cycle: the
    // current-stream micro-op source_writer, an earlier lane of this cycle
    // with source_same_cycle, or the register file without source_live.
    output logic [ISSUE_LANES-1:0][1:0] source_live,
    output logic [ISSUE_LANES-1:0][1:0] source_same_cycle,
    output pipeline_pkg::tag_t [ISSUE_LANES-1:0][1:0] source_writer
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int INDEX_W = $clog2(REGISTER_COUNT);

    logic [REGISTER_COUNT-1:0] writer_valid; // a writer is in flight; x0 stays low
    logic [REGISTER_COUNT-1:0] writer_current; // the youngest writer belongs to the current stream
    tag_t [REGISTER_COUNT-1:0] writer_tag;
    latency_t [REGISTER_COUNT-1:0] countdown; // meaningful only with writer_valid
    logic [REGISTER_COUNT-1:0] unpredictable_valid; // an unpredictable writer is in flight
    tag_t [REGISTER_COUNT-1:0] unpredictable_tag; // the youngest such writer

    tag_t [CLEAR_LANES-1:0] clear_tag;

    for (genvar k = 0; k < CLEAR_LANES; k++) begin : clear_lanes
        assign clear_tag[k] = head + tag_t'(k);
    end

    // One-hot: the clear lane that holds tag, if any.
    function automatic logic [CLEAR_LANES-1:0] lane_of(input tag_t tag, input tag_t [CLEAR_LANES-1:0] lanes);
        logic [CLEAR_LANES-1:0] hits;

        for (int k = 0; k < CLEAR_LANES; k++) begin
            hits[k] = tag == lanes[k];
        end
        return hits;
    endfunction

    // Queries. A source written by an earlier lane of this cycle takes that
    // lane's markup: gem5 overwrites returnCycle with the youngest writer's.
    // Such a writer is in flight whatever leaves.
    always_comb begin
        for (int lane = 0; lane < ISSUE_LANES; lane++) begin
            logic [1:0] reads; // the source reads a register other than x0
            logic [1:0] same_cycle_late; // the last earlier lane that writes it delivers too late
            logic [1:0] same_cycle_unpredictable;
            logic [1:0] stored_valid;
            logic [1:0] stored_late; // the stored countdown exceeds the lane's
            logic [1:0] stored_unpredictable;
            logic [1:0][CLEAR_LANES-1:0] stored_lane; // the clear lane of the stored writer
            logic [1:0][CLEAR_LANES-1:0] unpredictable_lane;

            for (int source = 0; source < 2; source++) begin
                regidx_t register;
                logic [INDEX_W-1:0] index;

                register = lane_source[lane][source];
                index = INDEX_W'(register);
                reads[source] = lane_read[lane][source] && register != '0;
                stored_valid[source] = writer_valid[index];
                stored_late[source] = countdown[index] > lane_relative_lat[lane];
                stored_unpredictable[source] = unpredictable_valid[index];
                stored_lane[source] = lane_of(writer_tag[index], clear_tag);
                unpredictable_lane[source] = lane_of(unpredictable_tag[index], clear_tag);
                source_same_cycle[lane][source] = 1'b0;
                source_live[lane][source] = writer_valid[index] && writer_current[index];
                source_writer[lane][source] = writer_tag[index];
                same_cycle_late[source] = 1'b0;
                same_cycle_unpredictable[source] = 1'b0;
                for (int earlier = 0; earlier < lane; earlier++) begin
                    if (lane_writes[earlier] && lane_rd[earlier] == register) begin
                        source_same_cycle[lane][source] = 1'b1;
                        source_live[lane][source] = 1'b1;
                        source_writer[lane][source] = lane_tag[earlier];
                        same_cycle_late[source] = lane_return_lat[earlier] > lane_relative_lat[lane];
                        same_cycle_unpredictable[source] = same_cycle_unpredictable[source] ||
                            (UNPREDICTABLE && lane_unpredictable[earlier]);
                    end
                end
                source_pending[lane][source] = reads[source] &&
                    (source_same_cycle[lane][source] || stored_valid[source]);
            end

            for (int pops = 0; pops <= CLEAR_LANES; pops++) begin
                logic [CLEAR_LANES-1:0] stays; // clear lanes that do not leave
                logic [1:0] blocks;

                stays = {CLEAR_LANES{1'b1}} << pops;
                for (int source = 0; source < 2; source++) begin
                    logic stored_blocks;
                    logic unpredictable_blocks;

                    stored_blocks = stored_valid[source] && stored_late[source] &&
                        (stored_lane[source] & ~stays) == '0;
                    unpredictable_blocks = stored_unpredictable[source] &&
                        (unpredictable_lane[source] & ~stays) == '0;
                    blocks[source] = reads[source] && (same_cycle_unpredictable[source] || unpredictable_blocks ||
                        (source_same_cycle[lane][source] ? same_cycle_late[source] : stored_blocks));
                end
                can_issue[pops][lane] = blocks == '0;
            end
        end
    end

    // The lane whose markup a register takes: the youngest that issues.
    logic [REGISTER_COUNT-1:0][ISSUE_LANES-1:0] marks;
    logic [REGISTER_COUNT-1:0] writer_leaves;

    always_comb begin
        for (int register = 0; register < REGISTER_COUNT; register++) begin
            for (int lane = 0; lane < ISSUE_LANES; lane++) begin
                marks[register][lane] = register != 0 && issued[lane] && lane_writes[lane] &&
                    lane_rd[lane] == regidx_t'(register);
            end
            writer_leaves[register] = (lane_of(writer_tag[register], clear_tag) & leaves) != '0;
        end
    end

    // A markup replaces the register's latency and writer (no maximum), as
    // in gem5 markupInstDests.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            writer_valid <= '0;
            writer_current <= '0;
            writer_tag <= '0;
            countdown <= '0;
        end
        else begin
            for (int register = 1; register < REGISTER_COUNT; register++) begin
                if (writer_leaves[register]) begin
                    writer_valid[register] <= 1'b0;
                end
                if (flush) begin
                    writer_current[register] <= 1'b0;
                end
                if (countdown[register] != '0) begin
                    countdown[register] <= countdown[register] - 1'b1;
                end
                for (int lane = 0; lane < ISSUE_LANES; lane++) begin
                    if (marks[register][lane]) begin
                        writer_valid[register] <= 1'b1;
                        writer_current[register] <= 1'b1;
                        writer_tag[register] <= lane_tag[lane];
                        countdown[register] <= lane_return_lat[lane] != '0 ? lane_return_lat[lane] - 1'b1 : '0;
                    end
                end
            end
        end
    end

    if (UNPREDICTABLE) begin : unpredictable_writers
        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                unpredictable_valid <= '0;
                unpredictable_tag <= '0;
            end
            else begin
                for (int register = 1; register < REGISTER_COUNT; register++) begin
                    if ((lane_of(unpredictable_tag[register], clear_tag) & leaves) != '0) begin
                        unpredictable_valid[register] <= 1'b0;
                    end
                    for (int lane = 0; lane < ISSUE_LANES; lane++) begin
                        if (marks[register][lane] && lane_unpredictable[lane]) begin
                            unpredictable_valid[register] <= 1'b1;
                            unpredictable_tag[register] <= lane_tag[lane];
                        end
                    end
                end
            end
        end
    end
    else begin : predictable_writers
        assign unpredictable_valid = '0;
        assign unpredictable_tag = '0;
    end
endmodule
`endif // SCOREBOARD_SV
