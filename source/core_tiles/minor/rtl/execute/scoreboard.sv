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
    parameter bit UNPREDICTABLE = core_uarch_pkg::MEM_EXTRA_ASSUMED_LAT == 0,
    parameter bit STORED_QUERY = 1'b0,
    parameter bit UNIFORM_SRC_LAT = 1'b0,
    parameter int UNIFORM_LAT = 1,
    parameter bit SHARED_4UOP = 1'b0,
    parameter int MAX_REL_LAT = 0, // >0: upper bound on lane_relative_lat
    parameter bit DIRECT_POP_COUNT = 1'b0 // 1: use pop_count_in directly instead of counting leaves
) (
    input logic clk,
    input logic n_rst,
    input logic flush,
    input pipeline_pkg::tag_t head, // in-flight head at the start of the cycle
    input logic [CLEAR_LANES-1:0] leaves, // a prefix: tag head+k leaves
    input logic [$clog2(CLEAR_LANES + 1)-1:0] pop_count_in, // read only with DIRECT_POP_COUNT
    input logic [$clog2(CLEAR_LANES + 1)-1:0] pop_count_no_imm, // read only with DIRECT_POP_COUNT
    input logic [$clog2(CLEAR_LANES + 1)-1:0] pop_count_imm_ok, // read only with DIRECT_POP_COUNT
    input logic [$clog2(CLEAR_LANES + 1)-1:0] pop_count_imm_fault, // read only with DIRECT_POP_COUNT
    input logic imm_valid, // read only with DIRECT_POP_COUNT
    input logic imm_fault, // read only with DIRECT_POP_COUNT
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
    // Optional stored-buffer-only query (used with STORED_QUERY to decouple
    // execute_can_reserve from arriving decode groups and stream_reg).
    input logic [ISSUE_LANES-1:0][1:0] stored_lane_read,
    input riscv_pkg::regidx_t [ISSUE_LANES-1:0][1:0] stored_lane_source,
    input execute_pkg::latency_t [ISSUE_LANES-1:0] stored_lane_relative_lat,
    input logic [ISSUE_LANES-1:0] stored_lane_writes,
    input riscv_pkg::regidx_t [ISSUE_LANES-1:0] stored_lane_rd,
    input execute_pkg::latency_t [ISSUE_LANES-1:0] stored_lane_return_lat,
    input logic [ISSUE_LANES-1:0] stored_lane_unpredictable,
    output logic [CLEAR_LANES:0][ISSUE_LANES-1:0] stored_can_issue,
    // The source reads a register with a writer in flight at the start of the
    // cycle, or in an earlier lane: source_writer, which may leave this cycle.
    output logic [ISSUE_LANES-1:0][1:0] source_pending,
    // Where each source's value comes from, as of the start of the cycle: the
    // current-stream micro-op source_writer, an earlier lane of this cycle
    // with source_same_cycle, or the register file without source_live.
    output logic [ISSUE_LANES-1:0][1:0] source_live,
    output logic [ISSUE_LANES-1:0][1:0] source_same_cycle,
    output pipeline_pkg::tag_t [ISSUE_LANES-1:0][1:0] source_writer,
    // Select signals for SHARED_4UOP mode (when enabled, stored_lane_* carries
    // stored candidates s0/s1 and lane_* carries arriving decode lanes g0/g1;
    // all four share one set of 32:1 register-table lookups before selection).
    input logic s0_valid,
    input logic s1_valid,
    input logic g0_current,
    // Optional separate markup inputs so write-side tracking can use the final
    // selected candidates while queries share raw registered inputs.
    input logic [ISSUE_LANES-1:0] mark_writes,
    input riscv_pkg::regidx_t [ISSUE_LANES-1:0] mark_rd,
    input execute_pkg::latency_t [ISSUE_LANES-1:0] mark_return_lat,
    input logic [ISSUE_LANES-1:0] mark_unpredictable,
    input logic use_mark_ports
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int INDEX_W = $clog2(REGISTER_COUNT);
    localparam int CLEAR_COUNT_W = $clog2(CLEAR_LANES + 1);
    localparam int FAST_LAT_MAX = 2;
    localparam int FAST_LAT_W = $clog2(FAST_LAT_MAX + 1);
    localparam bit FAST_LATE_ONLY = MAX_REL_LAT > 0 && MAX_REL_LAT <= FAST_LAT_MAX;

    logic [REGISTER_COUNT-1:0] writer_valid; // a writer is in flight; x0 stays low
    logic [REGISTER_COUNT-1:0] writer_current; // the youngest writer belongs to the current stream
    tag_t [REGISTER_COUNT-1:0] writer_tag;
    // Registered (writer_tag - head) and its clamp to 0..CLEAR_LANES keep head
    // off every scoreboard read path and save 31 5-bit subtractors.
    tag_t [REGISTER_COUNT-1:0] writer_off_r;
    logic [REGISTER_COUNT-1:0][CLEAR_COUNT_W-1:0] writer_clear_dist_r;
    latency_t [REGISTER_COUNT-1:0] countdown; // meaningful only with writer_valid
    // Registered (writer_valid && countdown > lat) per common source latency.
    logic [FAST_LAT_MAX:0][REGISTER_COUNT-1:0] reg_late_r;
    logic [REGISTER_COUNT-1:0] unpredictable_valid; // an unpredictable writer is in flight
    tag_t [REGISTER_COUNT-1:0] unpredictable_tag; // the youngest such writer
    tag_t [REGISTER_COUNT-1:0] unpred_off_r;
    logic [REGISTER_COUNT-1:0][CLEAR_COUNT_W-1:0] unpred_clear_dist_r;

    (* max_fanout = 16 *) logic [CLEAR_COUNT_W-1:0] pop_count; // number of leaving lanes in prefix leaves
    logic [REGISTER_COUNT-1:0][CLEAR_COUNT_W-1:0] writer_clear_dist; // clamped tag - head in 0..CLEAR_LANES
    logic [REGISTER_COUNT-1:0][CLEAR_COUNT_W-1:0] unpred_clear_dist;

    function automatic logic [CLEAR_COUNT_W-1:0] clamp_dist(input tag_t diff);
        return diff < tag_t'(CLEAR_LANES) ? CLEAR_COUNT_W'(diff) : CLEAR_COUNT_W'(CLEAR_LANES);
    endfunction

    always_comb begin
        if (DIRECT_POP_COUNT) begin
            pop_count = pop_count_in;
        end
        else begin
            pop_count = '0;
            for (int k = 0; k < CLEAR_LANES; k++) begin
                if (leaves[k]) begin
                    pop_count = CLEAR_COUNT_W'(k + 1);
                end
            end
        end
        writer_clear_dist = writer_clear_dist_r;
        unpred_clear_dist = UNPREDICTABLE ? unpred_clear_dist_r : '{default: CLEAR_COUNT_W'(CLEAR_LANES)};
    end

    // Per-source register-table lookup result (independent of same-cycle RAW).
    typedef struct packed {
        logic valid;
        logic current;
        tag_t tag;
        logic [CLEAR_COUNT_W-1:0] dist_v;
        logic late;
        logic unpred_valid;
        logic [CLEAR_COUNT_W-1:0] unpred_dist;
    } src_lookup_t;

    function automatic src_lookup_t lookup_source(
        input regidx_t register,
        input latency_t rel_lat,
        input logic [REGISTER_COUNT-1:0] w_valid,
        input logic [REGISTER_COUNT-1:0] w_current,
        input tag_t [REGISTER_COUNT-1:0] w_tag,
        input logic [REGISTER_COUNT-1:0][CLEAR_COUNT_W-1:0] w_dist,
        input logic [FAST_LAT_MAX:0][REGISTER_COUNT-1:0] late_r,
        input latency_t [REGISTER_COUNT-1:0] cd,
        input logic [REGISTER_COUNT-1:0] u_valid,
        input logic [REGISTER_COUNT-1:0][CLEAR_COUNT_W-1:0] u_dist
    );
        src_lookup_t res;
        logic [INDEX_W-1:0] index;
        logic [FAST_LAT_MAX:0] late_vec;

        index = INDEX_W'(register);
        res.valid = w_valid[index];
        res.current = w_current[index];
        res.tag = w_tag[index];
        res.dist_v = w_dist[index];
        for (int lat = 0; lat <= FAST_LAT_MAX; lat++) begin
            late_vec[lat] = late_r[lat][index];
        end
        if (FAST_LATE_ONLY || int'(rel_lat) <= FAST_LAT_MAX) begin
            res.late = late_vec[FAST_LAT_W'(rel_lat)];
        end
        else begin
            res.late = w_valid[index] && cd[index] > rel_lat;
        end
        res.unpred_valid = UNPREDICTABLE && u_valid[index];
        res.unpred_dist = UNPREDICTABLE ? u_dist[index] : '0;
        return res;
    endfunction

    // Per-source timing lookup for SHARED_4UOP (excludes 5-bit writer_tag,
    // which is looked up only on the two selected active candidates).
    typedef struct packed {
        logic valid;
        logic live;
        logic [CLEAR_COUNT_W-1:0] dist_v;
        logic late;
        logic unpred_valid;
        logic [CLEAR_COUNT_W-1:0] unpred_dist;
    } timing_lookup_t;

    function automatic timing_lookup_t lookup_timing(
        input regidx_t register,
        input latency_t rel_lat,
        input logic [REGISTER_COUNT-1:0] w_valid,
        input logic [REGISTER_COUNT-1:0] w_live,
        input logic [REGISTER_COUNT-1:0][CLEAR_COUNT_W-1:0] w_dist,
        input logic [FAST_LAT_MAX:0][REGISTER_COUNT-1:0] late_r,
        input latency_t [REGISTER_COUNT-1:0] cd,
        input logic [REGISTER_COUNT-1:0] u_valid,
        input logic [REGISTER_COUNT-1:0][CLEAR_COUNT_W-1:0] u_dist
    );
        timing_lookup_t res;
        logic [INDEX_W-1:0] index;
        logic [FAST_LAT_MAX:0] late_vec;

        index = INDEX_W'(register);
        res.valid = w_valid[index];
        res.live = w_live[index];
        res.dist_v = w_dist[index];
        for (int lat = 0; lat <= FAST_LAT_MAX; lat++) begin
            late_vec[lat] = late_r[lat][index];
        end
        if (FAST_LATE_ONLY || int'(rel_lat) <= FAST_LAT_MAX) begin
            res.late = late_vec[FAST_LAT_W'(rel_lat)];
        end
        else begin
            res.late = w_valid[index] && cd[index] > rel_lat;
        end
        res.unpred_valid = UNPREDICTABLE && u_valid[index];
        res.unpred_dist = UNPREDICTABLE ? u_dist[index] : '0;
        return res;
    endfunction

    // Queries. In SHARED_4UOP mode (ISSUE_LANES == 2 && STORED_QUERY), the
    // four registered micro-ops {s0, s1, g0, g1} share timing, valid/live,
    // 5-bit writer_tag and pairwise same-cycle RAW comparisons at t=0 so
    // g0_current (carrying stream) selects after the 32:1 register muxes.
    if (SHARED_4UOP && STORED_QUERY && ISSUE_LANES == 2) begin : shared_4uop_queries
        // Indices: 0 = s0, 1 = s1, 2 = g0, 3 = g1.
        timing_lookup_t [3:0][1:0] uop_lu;
        tag_t [3:0][1:0] uop_writer;
        logic [3:0][1:0] uop_reads;
        regidx_t [3:0][1:0] uop_src;
        latency_t [3:0] uop_rel_lat;
        logic [3:0] uop_writes;
        regidx_t [3:0] uop_rd;
        latency_t [3:0] uop_ret_lat;
        logic [3:0] uop_unpred;
        logic [REGISTER_COUNT-1:0] writer_live_vec;
        // Precomputed same-cycle RAW hit and force-block for the five possible
        // (c0, c1) candidate pairs: 0=(s0,s1), 1=(s0,g0), 2=(s0,g1), 3=(g0,g1), 4=(g1,g1).
        logic [4:0][1:0] pair_sc_hit;
        logic [4:0] pair_force_blk;

        assign writer_live_vec = writer_valid & writer_current;

        always_comb begin
            for (int s = 0; s < 2; s++) begin
                uop_src[0][s] = stored_lane_source[0][s];
                uop_src[1][s] = stored_lane_source[1][s];
                uop_src[2][s] = lane_source[0][s];
                uop_src[3][s] = lane_source[1][s];
                uop_reads[0][s] = stored_lane_read[0][s] && stored_lane_source[0][s] != '0;
                uop_reads[1][s] = stored_lane_read[1][s] && stored_lane_source[1][s] != '0;
                uop_reads[2][s] = lane_read[0][s] && lane_source[0][s] != '0;
                uop_reads[3][s] = lane_read[1][s] && lane_source[1][s] != '0;
            end
            uop_rel_lat[0] = stored_lane_relative_lat[0];
            uop_rel_lat[1] = stored_lane_relative_lat[1];
            uop_rel_lat[2] = lane_relative_lat[0];
            uop_rel_lat[3] = lane_relative_lat[1];
            uop_writes[0] = stored_lane_writes[0];
            uop_writes[1] = stored_lane_writes[1];
            uop_writes[2] = lane_writes[0];
            uop_writes[3] = lane_writes[1];
            uop_rd[0] = stored_lane_rd[0];
            uop_rd[1] = stored_lane_rd[1];
            uop_rd[2] = lane_rd[0];
            uop_rd[3] = lane_rd[1];
            uop_ret_lat[0] = stored_lane_return_lat[0];
            uop_ret_lat[1] = stored_lane_return_lat[1];
            uop_ret_lat[2] = lane_return_lat[0];
            uop_ret_lat[3] = lane_return_lat[1];
            uop_unpred[0] = stored_lane_unpredictable[0];
            uop_unpred[1] = stored_lane_unpredictable[1];
            uop_unpred[2] = lane_unpredictable[0];
            uop_unpred[3] = lane_unpredictable[1];

            for (int u = 0; u < 4; u++) begin
                for (int s = 0; s < 2; s++) begin
                    uop_lu[u][s] = lookup_timing(uop_src[u][s], uop_rel_lat[u],
                        writer_valid, writer_live_vec, writer_clear_dist,
                        reg_late_r, countdown, unpredictable_valid, unpred_clear_dist);
                    uop_writer[u][s] = writer_tag[INDEX_W'(uop_src[u][s])];
                end
            end

            begin : eval_pairs
                localparam int PA [5] = '{0, 0, 0, 2, 3};
                localparam int PB [5] = '{1, 2, 3, 3, 3};

                for (int p = 0; p < 5; p++) begin
                    logic [1:0] hit;
                    logic late_cmp;
                    logic unpred_a;

                    late_cmp = uop_ret_lat[PA[p]] > uop_rel_lat[PB[p]];
                    unpred_a = UNPREDICTABLE && uop_unpred[PA[p]];
                    for (int s = 0; s < 2; s++) begin
                        hit[s] = uop_writes[PA[p]] && (uop_rd[PA[p]] == uop_src[PB[p]][s]);
                    end
                    pair_sc_hit[p] = hit;
                    pair_force_blk[p] = (late_cmp || unpred_a) &&
                        ((uop_reads[PB[p]][0] && hit[0]) || (uop_reads[PB[p]][1] && hit[1]));
                end
            end

            // Stored pair (s0, s1) directly from uop 0 and uop 1.
            begin : eval_stored
                logic [1:0][1:0] sc_hit;
                logic [1:0][1:0] need_clear;
                logic [1:0] force_blk;

                sc_hit[0] = 2'b00;
                sc_hit[1] = pair_sc_hit[0];
                force_blk[0] = 1'b0;
                force_blk[1] = pair_force_blk[0];
                for (int lane = 0; lane < 2; lane++) begin
                    for (int s = 0; s < 2; s++) begin
                        need_clear[lane][s] = uop_reads[lane][s] && !sc_hit[lane][s] && uop_lu[lane][s].late;
                    end
                    for (int pops = 0; pops <= CLEAR_LANES; pops++) begin
                        logic b0;
                        logic b1;

                        b0 = need_clear[lane][0] && (uop_lu[lane][0].dist_v >= CLEAR_COUNT_W'(pops));
                        b1 = need_clear[lane][1] && (uop_lu[lane][1].dist_v >= CLEAR_COUNT_W'(pops));
                        if (!UNPREDICTABLE) begin
                            stored_can_issue[pops][lane] = !force_blk[lane] && !b0 && !b1;
                        end
                        else begin
                            logic u0;
                            logic u1;

                            u0 = uop_reads[lane][0] && uop_lu[lane][0].unpred_valid &&
                                (uop_lu[lane][0].unpred_dist >= CLEAR_COUNT_W'(pops));
                            u1 = uop_reads[lane][1] && uop_lu[lane][1].unpred_valid &&
                                (uop_lu[lane][1].unpred_dist >= CLEAR_COUNT_W'(pops));
                            stored_can_issue[pops][lane] = !force_blk[lane] && !b0 && !b1 && !u0 && !u1;
                        end
                    end
                end
            end

            // Active candidate pair (c0, c1) selected after timing, writer_tag and pair lookups.
            begin : eval_active
                timing_lookup_t [1:0][1:0] c_lu;
                logic [1:0][1:0] c_reads;
                tag_t [1:0][1:0] c_writer;
                logic [1:0] arr0_reads;
                tag_t [1:0] arr0_writer;
                timing_lookup_t [1:0] arr0_lu;
                logic [1:0][1:0] sc_hit;
                logic [1:0][1:0] need_clear;
                logic [1:0] force_blk;

                arr0_lu = g0_current ? uop_lu[2] : uop_lu[3];
                arr0_reads = g0_current ? uop_reads[2] : uop_reads[3];
                arr0_writer = g0_current ? uop_writer[2] : uop_writer[3];

                c_lu[0] = s0_valid ? uop_lu[0] : arr0_lu;
                c_reads[0] = s0_valid ? uop_reads[0] : arr0_reads;
                c_writer[0] = s0_valid ? uop_writer[0] : arr0_writer;

                c_lu[1] = s1_valid ? uop_lu[1] : (s0_valid ? arr0_lu : uop_lu[3]);
                c_reads[1] = s1_valid ? uop_reads[1] : (s0_valid ? arr0_reads : uop_reads[3]);
                c_writer[1] = s1_valid ? uop_writer[1] : (s0_valid ? arr0_writer : uop_writer[3]);

                sc_hit[0] = 2'b00;
                force_blk[0] = 1'b0;
                if (s0_valid) begin
                    sc_hit[1] = s1_valid ? pair_sc_hit[0] : (g0_current ? pair_sc_hit[1] : pair_sc_hit[2]);
                    force_blk[1] = s1_valid ? pair_force_blk[0] : (g0_current ? pair_force_blk[1] : pair_force_blk[2]);
                end
                else begin
                    sc_hit[1] = g0_current ? pair_sc_hit[3] : pair_sc_hit[4];
                    force_blk[1] = g0_current ? pair_force_blk[3] : pair_force_blk[4];
                end

                for (int lane = 0; lane < 2; lane++) begin
                    for (int s = 0; s < 2; s++) begin
                        source_same_cycle[lane][s] = sc_hit[lane][s];
                        source_live[lane][s] = sc_hit[lane][s] || c_lu[lane][s].live;
                        source_writer[lane][s] = sc_hit[lane][s] ? lane_tag[0] : c_writer[lane][s];
                        source_pending[lane][s] = c_reads[lane][s] && (sc_hit[lane][s] || c_lu[lane][s].valid);
                        need_clear[lane][s] = c_reads[lane][s] && !sc_hit[lane][s] && c_lu[lane][s].late;
                    end
                    for (int pops = 0; pops <= CLEAR_LANES; pops++) begin
                        logic b0;
                        logic b1;

                        b0 = need_clear[lane][0] && (c_lu[lane][0].dist_v >= CLEAR_COUNT_W'(pops));
                        b1 = need_clear[lane][1] && (c_lu[lane][1].dist_v >= CLEAR_COUNT_W'(pops));
                        if (!UNPREDICTABLE) begin
                            can_issue[pops][lane] = !force_blk[lane] && !b0 && !b1;
                        end
                        else begin
                            logic u0;
                            logic u1;

                            u0 = c_reads[lane][0] && c_lu[lane][0].unpred_valid &&
                                (c_lu[lane][0].unpred_dist >= CLEAR_COUNT_W'(pops));
                            u1 = c_reads[lane][1] && c_lu[lane][1].unpred_valid &&
                                (c_lu[lane][1].unpred_dist >= CLEAR_COUNT_W'(pops));
                            can_issue[pops][lane] = !force_blk[lane] && !b0 && !b1 && !u0 && !u1;
                        end
                    end
                end
            end
        end
    end
    else begin : generic_queries

        always_comb begin
            for (int lane = 0; lane < ISSUE_LANES; lane++) begin
                logic [1:0] reads;
                logic [1:0] same_cycle_late;
                logic [1:0] same_cycle_unpredictable;
                src_lookup_t [1:0] lu;
                logic [1:0] need_clear;
                logic force_blk;

                for (int source = 0; source < 2; source++) begin
                    regidx_t register;

                    register = lane_source[lane][source];
                    reads[source] = lane_read[lane][source] && register != '0;
                    lu[source] = lookup_source(register, lane_relative_lat[lane],
                        writer_valid, writer_current, writer_tag, writer_clear_dist,
                        reg_late_r, countdown, unpredictable_valid, unpred_clear_dist);
                    source_same_cycle[lane][source] = 1'b0;
                    source_live[lane][source] = lu[source].valid && lu[source].current;
                    source_writer[lane][source] = lu[source].tag;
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
                        (source_same_cycle[lane][source] || lu[source].valid);
                    need_clear[source] = reads[source] && !source_same_cycle[lane][source] && lu[source].late;
                end
                force_blk = (reads[0] && source_same_cycle[lane][0] &&
                        (same_cycle_unpredictable[0] || same_cycle_late[0])) ||
                    (reads[1] && source_same_cycle[lane][1] &&
                        (same_cycle_unpredictable[1] || same_cycle_late[1]));

                for (int pops = 0; pops <= CLEAR_LANES; pops++) begin
                    logic b0;
                    logic b1;

                    b0 = need_clear[0] && (lu[0].dist_v >= CLEAR_COUNT_W'(pops));
                    b1 = need_clear[1] && (lu[1].dist_v >= CLEAR_COUNT_W'(pops));
                    if (!UNPREDICTABLE) begin
                        can_issue[pops][lane] = !force_blk && !b0 && !b1;
                    end
                    else begin
                        logic u0;
                        logic u1;

                        u0 = reads[0] && lu[0].unpred_valid && (lu[0].unpred_dist >= CLEAR_COUNT_W'(pops));
                        u1 = reads[1] && lu[1].unpred_valid && (lu[1].unpred_dist >= CLEAR_COUNT_W'(pops));
                        can_issue[pops][lane] = !force_blk && !b0 && !b1 && !u0 && !u1;
                    end
                end
            end
        end

        if (STORED_QUERY) begin : stored_queries
            always_comb begin
                for (int lane = 0; lane < ISSUE_LANES; lane++) begin
                    logic [1:0] reads;
                    logic [1:0] same_cycle;
                    logic [1:0] same_cycle_late;
                    logic [1:0] same_cycle_unpredictable;
                    src_lookup_t [1:0] lu;
                    logic [1:0] need_clear;
                    logic force_blk;

                    for (int source = 0; source < 2; source++) begin
                        regidx_t register;

                        register = stored_lane_source[lane][source];
                        reads[source] = stored_lane_read[lane][source] && register != '0;
                        lu[source] = lookup_source(register, stored_lane_relative_lat[lane],
                            writer_valid, writer_current, writer_tag, writer_clear_dist,
                            reg_late_r, countdown, unpredictable_valid, unpred_clear_dist);
                        same_cycle[source] = 1'b0;
                        same_cycle_late[source] = 1'b0;
                        same_cycle_unpredictable[source] = 1'b0;
                        for (int earlier = 0; earlier < lane; earlier++) begin
                            if (stored_lane_writes[earlier] && stored_lane_rd[earlier] == register) begin
                                same_cycle[source] = 1'b1;
                                same_cycle_late[source] = stored_lane_return_lat[earlier] > stored_lane_relative_lat[lane];
                                same_cycle_unpredictable[source] = same_cycle_unpredictable[source] ||
                                    (UNPREDICTABLE && stored_lane_unpredictable[earlier]);
                            end
                        end
                        need_clear[source] = reads[source] && !same_cycle[source] && lu[source].late;
                    end
                    force_blk = (reads[0] && same_cycle[0] && (same_cycle_unpredictable[0] || same_cycle_late[0])) ||
                        (reads[1] && same_cycle[1] && (same_cycle_unpredictable[1] || same_cycle_late[1]));

                    for (int pops = 0; pops <= CLEAR_LANES; pops++) begin
                        logic b0;
                        logic b1;

                        b0 = need_clear[0] && (lu[0].dist_v >= CLEAR_COUNT_W'(pops));
                        b1 = need_clear[1] && (lu[1].dist_v >= CLEAR_COUNT_W'(pops));
                        if (!UNPREDICTABLE) begin
                            stored_can_issue[pops][lane] = !force_blk && !b0 && !b1;
                        end
                        else begin
                            logic u0;
                            logic u1;

                            u0 = reads[0] && lu[0].unpred_valid && (lu[0].unpred_dist >= CLEAR_COUNT_W'(pops));
                            u1 = reads[1] && lu[1].unpred_valid && (lu[1].unpred_dist >= CLEAR_COUNT_W'(pops));
                            stored_can_issue[pops][lane] = !force_blk && !b0 && !b1 && !u0 && !u1;
                        end
                    end
                end
            end
        end
        else begin : no_stored_queries
            assign stored_can_issue = '0;
        end
    end

    // Precompute per-register rd match and decremented latencies independent of
    // late issued so issued enters countdown and writer_tag in minimal depth.
    logic [ISSUE_LANES-1:0] eff_mark_writes;
    regidx_t [ISSUE_LANES-1:0] eff_mark_rd;
    latency_t [ISSUE_LANES-1:0] eff_mark_return_lat;
    logic [ISSUE_LANES-1:0] eff_mark_unpredictable;
    logic [ISSUE_LANES-1:0][REGISTER_COUNT-1:0] rd_match;
    (* max_fanout = 16 *) logic [ISSUE_LANES-1:0] issued_buf;
    latency_t [ISSUE_LANES-1:0] lane_next_lat;
    logic [ISSUE_LANES-1:0][FAST_LAT_MAX:0] lane_next_late;
    logic [REGISTER_COUNT-1:0][ISSUE_LANES-1:0] marks;
    logic [REGISTER_COUNT-1:0] writer_leaves;
    logic [REGISTER_COUNT-1:0] unpred_leaves;

    assign eff_mark_writes = use_mark_ports ? mark_writes : lane_writes;
    assign eff_mark_rd = use_mark_ports ? mark_rd : lane_rd;
    assign eff_mark_return_lat = use_mark_ports ? mark_return_lat : lane_return_lat;
    assign eff_mark_unpredictable = use_mark_ports ? mark_unpredictable : lane_unpredictable;
    assign issued_buf = issued;

    always_comb begin
        for (int lane = 0; lane < ISSUE_LANES; lane++) begin
            lane_next_lat[lane] = eff_mark_return_lat[lane] != '0 ? eff_mark_return_lat[lane] - 1'b1 : '0;
            for (int lat = 0; lat <= FAST_LAT_MAX; lat++) begin
                lane_next_late[lane][lat] = int'(lane_next_lat[lane]) > lat;
            end
            for (int register = 0; register < REGISTER_COUNT; register++) begin
                rd_match[lane][register] = register != 0 && eff_mark_writes[lane] &&
                    eff_mark_rd[lane] == regidx_t'(register);
            end
        end
        for (int register = 0; register < REGISTER_COUNT; register++) begin
            for (int lane = 0; lane < ISSUE_LANES; lane++) begin
                marks[register][lane] = issued_buf[lane] && rd_match[lane][register];
            end
            writer_leaves[register] = writer_valid[register] && writer_clear_dist[register] < pop_count;
            unpred_leaves[register] = unpredictable_valid[register] && unpred_clear_dist[register] < pop_count;
        end
    end

    // A markup replaces the register's latency and writer (no maximum), as
    // in gem5 markupInstDests. Precompute lane_off and clamped lane_dist for
    // every pop count 0..CLEAR_LANES from registered lane_tag and head so late
    // pop_count enters writer_off_r and writer_clear_dist_r through one LUT6.
    localparam int LANE1 = ISSUE_LANES > 1 ? 1 : 0;

    tag_t [ISSUE_LANES-1:0][CLEAR_LANES:0] lane_off_by_pop;
    logic [ISSUE_LANES-1:0][CLEAR_LANES:0][CLEAR_COUNT_W-1:0] lane_dist_by_pop;
    (* max_fanout = 8 *) tag_t [ISSUE_LANES-1:0] lane_off_next;
    (* max_fanout = 8 *) logic [ISSUE_LANES-1:0][CLEAR_COUNT_W-1:0] lane_dist_next;

    always_comb begin
        for (int lane = 0; lane < ISSUE_LANES; lane++) begin
            tag_t base_off;

            base_off = lane_tag[lane] - head;
            for (int p = 0; p <= CLEAR_LANES; p++) begin
                tag_t off_p;

                off_p = base_off - tag_t'(p);
                lane_off_by_pop[lane][p] = off_p;
                lane_dist_by_pop[lane][p] = clamp_dist(off_p);
            end
            if (DIRECT_POP_COUNT) begin
                tag_t off_no_imm;
                tag_t off_imm_ok;
                tag_t off_imm_fault;
                logic [CLEAR_COUNT_W-1:0] dist_no_imm;
                logic [CLEAR_COUNT_W-1:0] dist_imm_ok;
                logic [CLEAR_COUNT_W-1:0] dist_imm_fault;

                off_no_imm = lane_off_by_pop[lane][pop_count_no_imm];
                off_imm_ok = lane_off_by_pop[lane][pop_count_imm_ok];
                off_imm_fault = lane_off_by_pop[lane][pop_count_imm_fault];
                dist_no_imm = lane_dist_by_pop[lane][pop_count_no_imm];
                dist_imm_ok = lane_dist_by_pop[lane][pop_count_imm_ok];
                dist_imm_fault = lane_dist_by_pop[lane][pop_count_imm_fault];
                lane_off_next[lane] = imm_valid ?
                    (imm_fault ? off_imm_fault : off_imm_ok) : off_no_imm;
                lane_dist_next[lane] = imm_valid ?
                    (imm_fault ? dist_imm_fault : dist_imm_ok) : dist_no_imm;
            end
            else begin
                lane_off_next[lane] = lane_off_by_pop[lane][pop_count];
                lane_dist_next[lane] = lane_dist_by_pop[lane][pop_count];
            end
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            writer_valid <= '0;
            writer_current <= '0;
            writer_tag <= '0;
            writer_off_r <= '0;
            writer_clear_dist_r <= '{default: CLEAR_COUNT_W'(CLEAR_LANES)};
            countdown <= '0;
            reg_late_r <= '0;
        end
        else begin
            for (int register = 1; register < REGISTER_COUNT; register++) begin
                tag_t stay_off;
                logic [CLEAR_COUNT_W-1:0] stay_dist;

                stay_off = writer_off_r[register] - tag_t'(pop_count);
                stay_dist = clamp_dist(stay_off);
                if (ISSUE_LANES == 2) begin
                    logic mark0;
                    logic mark1;
                    logic mark_any;

                    mark0 = issued_buf[0] && rd_match[0][register];
                    mark1 = issued_buf[LANE1] && rd_match[LANE1][register];
                    mark_any = mark0 || mark1;
                    writer_valid[register] <= mark0 || mark1 || (writer_valid[register] && !writer_leaves[register]);
                    writer_current[register] <= mark0 || mark1 || (writer_current[register] && !flush);
                    if (mark_any) begin
                        writer_tag[register] <= mark1 ? lane_tag[LANE1] : lane_tag[0];
                    end
                    writer_off_r[register] <= mark_any ?
                        (mark1 ? lane_off_next[LANE1] : lane_off_next[0]) : stay_off;
                    writer_clear_dist_r[register] <= mark_any ?
                        (mark1 ? lane_dist_next[LANE1] : lane_dist_next[0]) : stay_dist;
                    countdown[register] <= mark_any ? (mark1 ? lane_next_lat[LANE1] : lane_next_lat[0]) :
                        ((countdown[register] != '0) ? (countdown[register] - 1'b1) : '0);
                    for (int lat = 0; lat <= FAST_LAT_MAX; lat++) begin
                        logic stay_late;

                        if (lat < FAST_LAT_MAX) begin
                            stay_late = reg_late_r[lat + 1][register] && !writer_leaves[register];
                        end
                        else begin
                            stay_late = writer_valid[register] && !writer_leaves[register] &&
                                (int'(countdown[register]) > lat + 1);
                        end
                        reg_late_r[lat][register] <= mark_any ?
                            (mark1 ? lane_next_late[LANE1][lat] : lane_next_late[0][lat]) :
                            stay_late;
                    end
                end
                else begin
                    if (writer_leaves[register]) begin
                        writer_valid[register] <= 1'b0;
                    end
                    if (flush) begin
                        writer_current[register] <= 1'b0;
                    end
                    writer_off_r[register] <= stay_off;
                    writer_clear_dist_r[register] <= stay_dist;
                    if (countdown[register] != '0) begin
                        countdown[register] <= countdown[register] - 1'b1;
                    end
                    for (int lat = 0; lat <= FAST_LAT_MAX; lat++) begin
                        reg_late_r[lat][register] <= writer_valid[register] && !writer_leaves[register] &&
                            (int'(countdown[register]) > lat + 1);
                    end
                    for (int lane = 0; lane < ISSUE_LANES; lane++) begin
                        if (marks[register][lane]) begin
                            writer_valid[register] <= 1'b1;
                            writer_current[register] <= 1'b1;
                            writer_tag[register] <= lane_tag[lane];
                            writer_off_r[register] <= lane_off_next[lane];
                            writer_clear_dist_r[register] <= lane_dist_next[lane];
                            countdown[register] <= lane_next_lat[lane];
                            for (int lat = 0; lat <= FAST_LAT_MAX; lat++) begin
                                reg_late_r[lat][register] <= lane_next_late[lane][lat];
                            end
                        end
                    end
                end
            end
        end
    end

`ifndef SYNTHESIS
    always @(posedge clk or negedge n_rst) begin
        if (n_rst) begin
            if (SHARED_4UOP && STORED_QUERY && ISSUE_LANES == 2 && s1_valid && !s0_valid) begin
                $fatal(1, "scoreboard: s1_valid without s0_valid in SHARED_4UOP mode");
            end
            for (int r = 0; r < REGISTER_COUNT; r++) begin
                if (writer_valid[r]) begin
                    if (writer_off_r[r] !== tag_t'(writer_tag[r] - head) ||
                            writer_clear_dist_r[r] !== clamp_dist(tag_t'(writer_tag[r] - head))) begin
                        $fatal(1, "scoreboard: writer_off_r[%0d] mismatch", r);
                    end
                end
                if (UNPREDICTABLE && unpredictable_valid[r]) begin
                    if (unpred_off_r[r] !== tag_t'(unpredictable_tag[r] - head) ||
                            unpred_clear_dist_r[r] !== clamp_dist(tag_t'(unpredictable_tag[r] - head))) begin
                        $fatal(1, "scoreboard: unpred_off_r[%0d] mismatch", r);
                    end
                end
                for (int lat = 0; lat <= FAST_LAT_MAX; lat++) begin
                    if (reg_late_r[lat][r] !== (writer_valid[r] && int'(countdown[r]) > lat)) begin
                        $fatal(1, "scoreboard: reg_late_r[%0d][%0d] mismatch", lat, r);
                    end
                end
            end
        end
    end
`endif

    if (UNPREDICTABLE) begin : unpredictable_writers
        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                unpredictable_valid <= '0;
                unpredictable_tag <= '0;
                unpred_off_r <= '0;
                unpred_clear_dist_r <= '{default: CLEAR_COUNT_W'(CLEAR_LANES)};
            end
            else begin
                for (int register = 1; register < REGISTER_COUNT; register++) begin
                    tag_t u_stay_off;

                    u_stay_off = unpred_off_r[register] - tag_t'(pop_count);
                    if (unpred_leaves[register]) begin
                        unpredictable_valid[register] <= 1'b0;
                    end
                    unpred_off_r[register] <= u_stay_off;
                    unpred_clear_dist_r[register] <= clamp_dist(u_stay_off);
                    for (int lane = 0; lane < ISSUE_LANES; lane++) begin
                        if (marks[register][lane] && eff_mark_unpredictable[lane]) begin
                            unpredictable_valid[register] <= 1'b1;
                            unpredictable_tag[register] <= lane_tag[lane];
                            unpred_off_r[register] <= lane_off_next[lane];
                            unpred_clear_dist_r[register] <= lane_dist_next[lane];
                        end
                    end
                end
            end
        end
    end
    else begin : predictable_writers
        assign unpredictable_valid = '0;
        assign unpredictable_tag = '0;
        assign unpred_off_r = '0;
        assign unpred_clear_dist_r = '{default: CLEAR_COUNT_W'(CLEAR_LANES)};
    end
endmodule
`endif // SCOREBOARD_SV
