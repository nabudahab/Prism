// branch_predictor_tb cases integrated_random and integrated_16_random:
// 20000-cycle randomized stress of the integrated fetch2 predictor
// configuration (RECORDS=32 and RECORDS=16, COMMIT_WINDOW=4, BANKED_BTB=1,
// CONSECUTIVE_LANES=1) with consecutive two-lane PCs crossing 8-byte line
// boundaries across all offsets h0 = 0..3, random outcomes, squashes, RAS
// push/pop undo, and saturation/reset recovery.
// Run: make sim source/core_tiles/minor/core.toml BENCH=branch_predictor_tb

task automatic case_integrated_random(input string name);
    branch_info_t lanes [LOOKUPS];
    word_t base_pcs [6] = '{32'h100, 32'h102, 32'h104, 32'h106, 32'h300, 32'h504};
    word_t targets [4] = '{32'h100, 32'h106, 32'h300, 32'h504};
    int quiet;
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

    start_case(name);
    segments = 1;
    quiet = 0;
    for (int cycle = 0; cycle < 20000; cycle++) begin
        if (history_inexact || out_of_step) begin
            reset_case(name);
            segments++;
            quiet = 0;
        end
        first = 0;
        for (int idx = 0; idx < live.size(); idx++) begin
            if (live[idx].resolved) begin
                first = idx + 1;
            end
        end
        last = first;
        while (last < live.size() - 1 && !live[last].taken && live[last].branch.flags.conditional) begin
            last++;
        end
        // Occasionally allow crowding all the way to CASE_RECORDS so
        // saturation and post-reset recovery are exercised directly.
        crowded = live.size() > CASE_RECORDS - 4;
        position = -1;
        reason = BRANCH_NONE;
        target = '0;
        if (first < live.size() && ((crowded && $urandom_range(0, 7) != 0) || $urandom_range(0, 99) < 30)) begin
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
        if (!squash && quiet == 0 && $urandom_range(0, 99) < 70) begin
            word_t pc0;
            logic comp0;
            logic comp1;
            int kind0;
            int kind1;

            count = $urandom_range(1, LANES);
            pc0 = base_pcs[$urandom_range(0, 5)] + 32'($urandom_range(0, 3) * 2);
            comp0 = 1'($urandom_range(0, 1));
            comp1 = 1'($urandom_range(0, 1));
            kind0 = $urandom_range(0, 4);
            kind1 = $urandom_range(0, 4);
            lanes[0] = '{pc: pc0, compressed: comp0, flags: '{
                predicted: 1'b1,
                conditional: kind0 <= 1,
                is_call: kind0 == 2 || kind0 == 4,
                is_return: kind0 == 3 || kind0 == 4
            }};
            lanes[1] = '{pc: pc0 + (comp0 ? 32'd2 : 32'd4), compressed: comp1, flags: '{
                predicted: 1'b1,
                conditional: kind1 <= 1,
                is_call: kind1 == 2 || kind1 == 4,
                is_return: kind1 == 3 || kind1 == 4
            }};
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
    $display("branch_predictor_tb %s: %0d segments; history_inexact raised by %0d unrecorded predictions with RECORDS held, %0d unrecorded predictions waiting for an undo step, %0d squashes with undo steps pending, %0d dropped training outcomes",
        name, segments, inexact_causes[0], inexact_causes[1], inexact_causes[2], inexact_causes[3]);
endtask
