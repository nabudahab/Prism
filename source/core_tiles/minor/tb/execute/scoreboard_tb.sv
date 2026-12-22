`timescale 1ns/1ps
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"

// scoreboard in five trials, one DUT each, against a model of gem5's Minor
// Scoreboard in absolute cycles (gem5_minor_semantics.md 5.c): per register
// numResults, numUnpredictableResults, returnCycle and the youngest writer's
// tag. Commit clears act first: numResults falls, numUnpredictableResults
// falls for a memory clear while nonzero, and at zero results returnCycle
// and the writer reset. A lane may issue unless a source's returnCycle >
// now + its relative latency or the source has unpredictable results,
// counting the markups of earlier lanes (returnCycle = now + latency,
// overwriting). A lane waits for the youngest writer of its sources: an
// earlier lane of the same cycle, else the in-flight writer furthest from
// head. A source's value comes from that writer unless a flush came after
// the writer issued.
// Trial key (CLEAR_LANES, ISSUE_LANES, UNPREDICTABLE): (1,1,1), (4,2,1),
// (4,2,0), (2,2,1), (3,1,1). With UNPREDICTABLE every memory writer is
// unpredictable; without it none is, and lane_unpredictable is random noise.
// Stimulus, drawn on the falling edge: an in-flight list of issued micro-ops
// (two in three write a register from x1-x7) with consecutive tags retiring
// oldest first, none in half the cycles and up to CLEAR_LANES in the others;
// leaves carries the number retiring. Issue lanes read x0-x7 with relative
// latency 0-2 and return latency 0-RETURN_LAT_MAX, one writer in six a
// memory writer, issuing as a prefix of the lanes the model allows while the
// list holds fewer than INFLIGHT_DEPTH. One cycle in sixteen flushes and
// issues nothing.
// Every cycle the bench compares, for every lane, can_issue at every pop count
// up to the in-flight entries, the writer the lane waits for at the cycle's
// pop count, found from source_pending and source_writer, and source_live,
// source_same_cycle and source_writer of the sources read. Each trial must see
// at least 500 issues, 300 blocked lanes, 50 operands of a flushed writer and,
// where the trial allows them, 50 lanes blocked only by an unpredictable
// result and 50 same-cycle writers.
// Run: make sim source/core_tiles/minor/core.toml BENCH=scoreboard_tb
module scoreboard_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int TRIALS = 5;
    localparam int CLEAR_COUNTS [TRIALS] = '{1, 4, 4, 2, 3};
    localparam int ISSUE_COUNTS [TRIALS] = '{1, 2, 2, 2, 1};
    localparam bit UNPREDICTABLE [TRIALS] = '{1'b1, 1'b1, 1'b0, 1'b1, 1'b1};
    localparam int CYCLES = 6000;

    typedef struct packed {
        tag_t tag;
        logic writes;
        regidx_t rd;
        logic memory;
    } inflight_t;

    logic clk = 1'b0;
    logic n_rst = 1'b0;
    int cycle = 0;
    int errors = 0;
    int issues [TRIALS];
    int blocked [TRIALS];
    int unpredictable_blocks [TRIALS];
    int same_cycle_waits [TRIALS];
    int flushed_writers [TRIALS];

    always #5 clk = !clk;

    always @(posedge clk) begin
        cycle <= cycle + 1;
    end

    function automatic int age(input tag_t tag, input tag_t head);
        return int'(tag_t'(tag - head));
    endfunction

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        localparam int CLEARS = CLEAR_COUNTS[trial];
        localparam int ISSUES = ISSUE_COUNTS[trial];

        logic [CLEARS-1:0] leaves = '0;
        logic flush = 1'b0;
        logic [ISSUES-1:0][1:0] lane_read = '0;
        regidx_t [ISSUES-1:0][1:0] lane_source = '0;
        latency_t [ISSUES-1:0] lane_relative_lat = '0;
        logic [ISSUES-1:0] lane_writes = '0;
        regidx_t [ISSUES-1:0] lane_rd = '0;
        latency_t [ISSUES-1:0] lane_return_lat = '0;
        logic [ISSUES-1:0] lane_unpredictable = '0;
        tag_t [ISSUES-1:0] lane_tag = '0;
        logic [ISSUES-1:0] issued = '0;
        tag_t head = '0;
        logic [CLEARS:0][ISSUES-1:0] can_issue;
        logic [ISSUES-1:0][1:0] source_pending;
        logic [ISSUES-1:0] wait_valid; // what the outputs say the lane waits for
        logic [ISSUES-1:0] wait_same_cycle;
        tag_t [ISSUES-1:0] wait_tag;
        logic [ISSUES-1:0][1:0] source_live;
        logic [ISSUES-1:0][1:0] source_same_cycle;
        tag_t [ISSUES-1:0][1:0] source_writer;

        scoreboard #(
            .CLEAR_LANES(CLEARS),
            .ISSUE_LANES(ISSUES),
            .UNPREDICTABLE(UNPREDICTABLE[trial])
        ) dut (
            .clk(clk),
            .n_rst(n_rst),
            .flush(flush),
            .head(head),
            .leaves(leaves),
            .pop_count_in('0),
            .pop_count_no_imm('0),
            .pop_count_imm_ok('0),
            .pop_count_imm_fault('0),
            .imm_valid(1'b0),
            .imm_fault(1'b0),
            .lane_read(lane_read),
            .lane_source(lane_source),
            .lane_relative_lat(lane_relative_lat),
            .lane_writes(lane_writes),
            .lane_rd(lane_rd),
            .lane_return_lat(lane_return_lat),
            .lane_unpredictable(lane_unpredictable),
            .lane_tag(lane_tag),
            .issued(issued),
            .can_issue(can_issue),
            .stored_lane_read('0),
            .stored_lane_source('0),
            .stored_lane_relative_lat('0),
            .stored_lane_writes('0),
            .stored_lane_rd('0),
            .stored_lane_return_lat('0),
            .stored_lane_unpredictable('0),
            .stored_can_issue(),
            .source_pending(source_pending),
            .source_live(source_live),
            .source_same_cycle(source_same_cycle),
            .source_writer(source_writer),
            .s0_valid(1'b0),
            .s1_valid(1'b0),
            .g0_current(1'b0),
            .mark_writes('0),
            .mark_rd('0),
            .mark_return_lat('0),
            .mark_unpredictable('0),
            .use_mark_ports(1'b0)
        );

        // The youngest pending writer that does not leave this cycle. Tags are
        // consecutive from head, the issue lanes' behind the in-flight ones.
        always_comb begin
            for (int lane = 0; lane < ISSUES; lane++) begin
                wait_valid[lane] = 1'b0;
                wait_same_cycle[lane] = 1'b0;
                wait_tag[lane] = '0;
                for (int source = 0; source < 2; source++) begin
                    if (source_pending[lane][source] && age(source_writer[lane][source], head) >= $countones(leaves) &&
                            (!wait_valid[lane] ||
                            age(source_writer[lane][source], head) > age(wait_tag[lane], head))) begin
                        wait_valid[lane] = 1'b1;
                        wait_same_cycle[lane] = source_same_cycle[lane][source];
                        wait_tag[lane] = source_writer[lane][source];
                    end
                end
            end
        end

        int results [32];
        int unpredictable [32];
        int return_cycle [32];
        tag_t writer [32];
        logic writer_current [32]; // no flush since the youngest writer issued
        inflight_t inflight [$];
        tag_t next_tag;
        int popping; // in-flight entries retired this cycle
        logic [ISSUES-1:0] expected_can_issue;
        logic [CLEARS:0][ISSUES-1:0] expected_can_issue_after; // [n]: when n entries retire
        logic [CLEARS:0] predicted; // n is no more than the in-flight entries
        logic [ISSUES-1:0] expected_wait_valid;
        logic [ISSUES-1:0] expected_wait_same_cycle;
        tag_t [ISSUES-1:0] expected_wait_tag;
        logic [ISSUES-1:0] only_unpredictable;

        // Queries on the state after the clears of the first pops in-flight
        // entries, with the earlier lanes' markups; the cycle counter
        // advances at the next edge.
        task automatic predict(input int pops);
            int cleared_results [32];
            int cleared_unpredictable [32];
            int cleared_return [32];
            cleared_results = results;
            cleared_unpredictable = unpredictable;
            cleared_return = return_cycle;
            for (int lane = 0; lane < CLEARS; lane++) begin
                if (lane < pops && inflight[lane].writes) begin
                    int register;
                    register = int'(inflight[lane].rd);
                    cleared_results[register]--;
                    if (inflight[lane].memory && cleared_unpredictable[register] > 0) begin
                        cleared_unpredictable[register]--;
                    end
                    if (cleared_results[register] == 0) begin
                        cleared_return[register] = 0;
                    end
                end
            end
            for (int lane = 0; lane < ISSUES; lane++) begin
                logic late;
                logic unknown;
                int youngest_age;
                expected_wait_valid[lane] = 1'b0;
                expected_wait_same_cycle[lane] = 1'b0;
                expected_wait_tag[lane] = '0;
                late = 1'b0;
                unknown = 1'b0;
                youngest_age = -1;
                for (int source = 0; source < 2; source++) begin
                    int register;
                    int source_return;
                    int source_unpredictable;
                    logic same_cycle;
                    int writer_lane;
                    tag_t source_writer;
                    logic writer_valid;
                    register = int'(lane_source[lane][source]);
                    if (lane_read[lane][source] && register != 0) begin
                        source_return = cleared_return[register];
                        source_unpredictable = cleared_unpredictable[register];
                        writer_valid = cleared_results[register] > 0;
                        source_writer = writer[register];
                        same_cycle = 1'b0;
                        writer_lane = 0;
                        for (int earlier = 0; earlier < lane; earlier++) begin
                            if (lane_writes[earlier] && lane_rd[earlier] == regidx_t'(register)) begin
                                source_return = cycle + int'(lane_return_lat[earlier]);
                                source_unpredictable += int'(UNPREDICTABLE[trial] && lane_unpredictable[earlier]);
                                writer_valid = 1'b1;
                                source_writer = lane_tag[earlier];
                                same_cycle = 1'b1;
                                writer_lane = earlier;
                            end
                        end
                        if (source_return > cycle + int'(lane_relative_lat[lane])) begin
                            late = 1'b1;
                        end
                        if (source_unpredictable != 0) begin
                            unknown = 1'b1;
                        end
                        if (writer_valid) begin
                            int writer_age;
                            writer_age = same_cycle ? INFLIGHT_DEPTH + writer_lane : age(source_writer, head);
                            if (writer_age > youngest_age) begin
                                youngest_age = writer_age;
                                expected_wait_valid[lane] = 1'b1;
                                expected_wait_same_cycle[lane] = same_cycle;
                                expected_wait_tag[lane] = source_writer;
                            end
                        end
                    end
                end
                expected_can_issue[lane] = !late && !unknown;
                only_unpredictable[lane] = !late && unknown;
            end
        endtask

        // Where each source's value comes from at the start of the cycle.
        task automatic check_sources(input int lane);
            for (int source = 0; source < 2; source++) begin
                int register;
                logic live;
                logic same_cycle;
                tag_t source_tag;
                register = int'(lane_source[lane][source]);
                if (lane_read[lane][source] && register != 0) begin
                    live = results[register] > 0 && writer_current[register];
                    same_cycle = 1'b0;
                    source_tag = writer[register];
                    if (results[register] > 0 && !writer_current[register]) begin
                        flushed_writers[trial]++;
                    end
                    for (int earlier = 0; earlier < lane; earlier++) begin
                        if (lane_writes[earlier] && lane_rd[earlier] == regidx_t'(register)) begin
                            live = 1'b1;
                            same_cycle = 1'b1;
                            source_tag = lane_tag[earlier];
                        end
                    end
                    if (source_live[lane][source] !== live || (live && (source_same_cycle[lane][source] !== same_cycle ||
                            source_writer[lane][source] !== source_tag))) begin
                        $error("scoreboard_tb: trial %0d cycle %0d lane %0d source %0d: live %0d/%0d same %0d/%0d tag %0d/%0d",
                            trial, cycle, lane, source, source_live[lane][source], live,
                            source_same_cycle[lane][source], same_cycle, source_writer[lane][source], source_tag);
                        errors++;
                    end
                end
            end
        endtask

        always @(negedge clk) begin
            if (n_rst) begin
                int retiring;
                head = inflight.size() != 0 ? inflight[0].tag : next_tag;
                retiring = $urandom_range(1) == 0 ? 0 : $urandom_range(CLEARS);
                popping = retiring < inflight.size() ? retiring : inflight.size();
                leaves = ~({CLEARS{1'b1}} << popping);
                flush = $urandom_range(15) == 0;
                for (int lane = 0; lane < ISSUES; lane++) begin
                    lane_read[lane] = 2'($urandom_range(3));
                    lane_source[lane][0] = regidx_t'($urandom_range(7));
                    lane_source[lane][1] = regidx_t'($urandom_range(7));
                    lane_relative_lat[lane] = latency_t'($urandom_range(2));
                    lane_writes[lane] = $urandom_range(2) != 0;
                    lane_rd[lane] = regidx_t'($urandom_range(7, 1));
                    lane_return_lat[lane] = latency_t'($urandom_range(RETURN_LAT_MAX));
                    lane_unpredictable[lane] = lane_writes[lane] && $urandom_range(5) == 0;
                    lane_tag[lane] = next_tag + tag_t'(lane);
                end
                for (int pops = 0; pops <= CLEARS; pops++) begin
                    predicted[pops] = pops <= inflight.size();
                    if (predicted[pops]) begin
                        predict(pops);
                        expected_can_issue_after[pops] = expected_can_issue;
                    end
                end
                predict(popping);
                issued = '0;
                for (int lane = 0; lane < ISSUES; lane++) begin
                    if (!flush && (lane == 0 || issued[lane - 1]) && expected_can_issue[lane] &&
                            inflight.size() - popping + lane < INFLIGHT_DEPTH && $urandom_range(3) != 0) begin
                        issued[lane] = 1'b1;
                    end
                end
            end
        end

        always @(posedge clk) begin
            if (!n_rst) begin
                for (int register = 0; register < 32; register++) begin
                    results[register] = 0;
                    unpredictable[register] = 0;
                    return_cycle[register] = 0;
                    writer[register] = '0;
                    writer_current[register] = 1'b0;
                end
                inflight.delete();
                next_tag = '0;
                issues[trial] = 0;
                blocked[trial] = 0;
                unpredictable_blocks[trial] = 0;
                same_cycle_waits[trial] = 0;
                flushed_writers[trial] = 0;
            end
            else begin
                for (int lane = 0; lane < ISSUES; lane++) begin
                    for (int pops = 0; pops <= CLEARS; pops++) begin
                        if (predicted[pops] && can_issue[pops][lane] !== expected_can_issue_after[pops][lane]) begin
                            $error("scoreboard_tb: trial %0d cycle %0d lane %0d after %0d pops: can_issue %0d, expected %0d",
                                trial, cycle, lane, pops, can_issue[pops][lane], expected_can_issue_after[pops][lane]);
                            errors++;
                        end
                    end
                    if (wait_valid[lane] !== expected_wait_valid[lane] ||
                            (wait_valid[lane] && (wait_same_cycle[lane] !== expected_wait_same_cycle[lane] ||
                                wait_tag[lane] !== expected_wait_tag[lane]))) begin
                        $error("scoreboard_tb: trial %0d cycle %0d lane %0d: wait %0d/%0d same %0d/%0d tag %0d/%0d",
                            trial, cycle, lane, wait_valid[lane], expected_wait_valid[lane], wait_same_cycle[lane],
                            expected_wait_same_cycle[lane], wait_tag[lane], expected_wait_tag[lane]);
                        errors++;
                    end
                    check_sources(lane);
                    if (!expected_can_issue[lane]) begin
                        blocked[trial]++;
                    end
                    if (only_unpredictable[lane]) begin
                        unpredictable_blocks[trial]++;
                    end
                    if (expected_wait_valid[lane] && expected_wait_same_cycle[lane]) begin
                        same_cycle_waits[trial]++;
                    end
                end
                for (int index = 0; index < popping; index++) begin
                    inflight_t leaving;
                    leaving = inflight.pop_front();
                    if (leaving.writes) begin
                        results[leaving.rd]--;
                        if (leaving.memory && unpredictable[leaving.rd] > 0) begin
                            unpredictable[leaving.rd]--;
                        end
                        if (results[leaving.rd] == 0) begin
                            return_cycle[leaving.rd] = 0;
                        end
                    end
                end
                if (flush) begin
                    for (int register = 0; register < 32; register++) begin
                        writer_current[register] = 1'b0;
                    end
                end
                for (int lane = 0; lane < ISSUES; lane++) begin
                    if (issued[lane]) begin
                        inflight_t entry;
                        entry.tag = lane_tag[lane];
                        entry.writes = lane_writes[lane];
                        entry.rd = lane_rd[lane];
                        entry.memory = lane_unpredictable[lane];
                        inflight.push_back(entry);
                        issues[trial]++;
                        if (lane_writes[lane]) begin
                            results[lane_rd[lane]]++;
                            unpredictable[lane_rd[lane]] += int'(UNPREDICTABLE[trial] && lane_unpredictable[lane]);
                            return_cycle[lane_rd[lane]] = cycle + int'(lane_return_lat[lane]);
                            writer[lane_rd[lane]] = lane_tag[lane];
                            writer_current[lane_rd[lane]] = 1'b1;
                        end
                        next_tag = next_tag + 1'b1;
                    end
                end
            end
        end
    end

    initial begin
        repeat (3) @(posedge clk);
        #1;
        n_rst = 1'b1;
        repeat (CYCLES) @(posedge clk);
        for (int trial = 0; trial < TRIALS; trial++) begin
            $display("scoreboard_tb: trial %0d: %0d issues, %0d blocked, %0d unpredictable-only, %0d same-cycle waits, %0d flushed writers",
                trial, issues[trial], blocked[trial], unpredictable_blocks[trial], same_cycle_waits[trial],
                flushed_writers[trial]);
            if (issues[trial] < 500 || blocked[trial] < 300 || flushed_writers[trial] < 50 ||
                    (UNPREDICTABLE[trial] && unpredictable_blocks[trial] < 50) ||
                    (ISSUE_COUNTS[trial] > 1 && same_cycle_waits[trial] < 50)) begin
                $error("scoreboard_tb: trial %0d lacks coverage", trial);
                errors++;
            end
        end
        if (errors != 0) begin
            $fatal(1, "scoreboard_tb: %0d errors", errors);
        end
        $display("scoreboard_tb: PASS");
        $finish;
    end
endmodule
