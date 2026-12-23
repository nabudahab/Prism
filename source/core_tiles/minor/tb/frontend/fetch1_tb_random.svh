// fetch1_tb case random: 20000 cycles. Each cycle fetch2_can_reserve is high
// with 80% probability and hold_fetch toggles with 3%; 5% of cycles carry an
// execute redirect (UNPREDICTED, BAD_TARGET, BAD_PREDICTION or INTERRUPT,
// with SUSPEND and HALT rarer) to a random target with a prediction number
// up to two behind, and 8% a prediction, 80% of them for the current stream;
// some cycles carry both. Lookups take 0-3 cycles, 3% of them 30, and lines
// 0x700-0x73f fault. The model comparison is the check.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch1_tb

task automatic case_random();
    int roll;
    branch_reason_t reason;
    branch_reason_t reasons [6] = '{BRANCH_UNPREDICTED, BRANCH_BAD_TARGET, BRANCH_BAD_PREDICTION, BRANCH_INTERRUPT,
        BRANCH_SUSPEND, BRANCH_HALT};

    reset_case(DIRECT ? "random_direct" : "random");
    latency_max = 3;
    long_percent = 3;
    long_latency = 30;
    fault_low = 32'h700;
    fault_high = 32'h740;
    for (int step = 0; step < 20000; step++) begin
        exec_can_reserve = step[0];
        fetch2_can_reserve = $urandom_range(1, 100) <= 80;
        if ($urandom_range(1, 100) <= 3) begin
            hold_fetch = !hold_fetch;
        end
        roll = $urandom_range(1, 100);
        if (roll <= 5) begin
            reason = reasons[$urandom_range(0, 19) < 18 ? $urandom_range(0, 3) : $urandom_range(4, 5)];
            set_execute(reason, word_t'($urandom_range(0, 32'h3ff)) << 1, model_prediction - $urandom_range(0, 2));
        end
        if (roll <= 2 || (roll > 5 && roll <= 13)) begin
            set_prediction($urandom_range(1, 100) <= 80 ? model_stream : model_stream - 1,
                word_t'($urandom_range(0, 32'h3ff)) << 1);
        end
        idle(1);
    end
    $display("fetch1_tb random: %0d lines, %0d discards, %0d requests, at most %0d in flight", line_log.size(),
        discards, reserves, max_outstanding);
endtask
