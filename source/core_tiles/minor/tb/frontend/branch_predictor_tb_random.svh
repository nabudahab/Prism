// branch_predictor_tb case random: 20000 cycles. Each cycle may carry an
// outcome for a record execute could resolve next (any record from the
// oldest unresolved one up to the first predicted-taken or unconditional
// one; the conditional records skipped fall through without an outcome)
// with a reason and target consistent with its prediction, and one- or
// two-lane lookups from the pool, with different counters in the two lanes as
// consecutive instructions have, allocating all, some or none of the lanes.
// Lookups pause for at least the cycle after a squash, and outcomes with an
// update are forced while many records are live, so RECORDS bounds nothing
// unless committed records are slow to leave. A segment ends with a reset
// when history_inexact rises or after an allowed difference.
// Run: make sim source/core_tiles/minor/core.toml BENCH=branch_predictor_tb

task automatic case_random();
    branch_info_t lanes [LOOKUPS];
    word_t targets [4] = '{32'h200, 32'h304, 32'h600, 32'h40c};
    int quiet; // cycles left before lookups resume after a squash
    int segments;
    int first;
    int last;
    int position;
    branch_reason_t reason;
    word_t target;
    logic squash;
    logic crowded;
    int count;
    int allocate_count;

    start_case("random");
    segments = 1;
    quiet = 0;
    for (int cycle = 0; cycle < 20000; cycle++) begin
        if (history_inexact || out_of_step) begin
            reset_case("random");
            segments++;
            quiet = 0;
        end
        first = 0;
        for (int index = 0; index < live.size(); index++) begin
            if (live[index].resolved) begin
                first = index + 1;
            end
        end
        last = first;
        while (last < live.size() - 1 && !live[last].taken && live[last].branch.flags.conditional) begin
            last++;
        end
        crowded = live.size() > RECORDS - 10;
        position = -1;
        reason = BRANCH_NONE;
        target = '0;
        if (first < live.size() && (crowded || $urandom_range(0, 99) < 30)) begin
            position = $urandom_range(first, last);
            if (live[position].taken) begin
                case ($urandom_range(0, 9))
                    0, 1, 2, 3, 4: begin
                        reason = BRANCH_CORRECT;
                        target = live[position].target;
                    end

                    5, 6: begin
                        reason = crowded ? BRANCH_CORRECT : BRANCH_BAD_TARGET;
                        target = crowded ? live[position].target : targets[$urandom_range(0, 3)];
                        if (!crowded && target == live[position].target) begin
                            target = target + 32'h10;
                        end
                    end

                    default: begin
                        reason = BRANCH_BAD_PREDICTION;
                        target = fall_through(live[position].branch);
                    end
                endcase
            end
            else begin
                reason = BRANCH_UNPREDICTED;
                target = targets[$urandom_range(0, 3)];
            end
        end
        squash = position >= 0 && reason != BRANCH_CORRECT;
        count = 0;
        allocate_count = 0;
        if (!squash && quiet == 0 && live.size() < RECORDS - 6 && $urandom_range(0, 99) < 70) begin
            count = $urandom_range(1, LANES);
            for (int lane = 0; lane < LANES; lane++) begin
                lanes[lane] = pool[$urandom_range(0, POOL - 1)];
                while (lane > 0 && lanes[lane].pc % COUNTERS == lanes[0].pc % COUNTERS) begin
                    lanes[lane] = pool[$urandom_range(0, POOL - 1)];
                end
            end
            allocate_count = $urandom_range(0, 7) == 0 ? $urandom_range(0, count) : count;
        end
        step(position, reason, target, lanes, 0, count, allocate_count);
        if (squash) begin
            quiet = $urandom_range(0, 3) == 0 ? $urandom_range(2, 5) : 1;
        end
        else if (quiet != 0) begin
            quiet--;
        end
    end
    report();
    $display("branch_predictor_tb random: %0d segments; history_inexact raised by %0d unrecorded predictions with RECORDS held, %0d unrecorded predictions waiting for an undo step, %0d squashes with undo steps pending, %0d dropped training outcomes",
        segments, inexact_causes[0], inexact_causes[1], inexact_causes[2], inexact_causes[3]);
endtask
