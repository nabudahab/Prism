`timescale 1ns/1ps
`include "pipeline_pkg.vh"

// fu_pipeline in six trials, one DUT each, against a cycle model of gem5's
// FUPipeline (gem5_minor_semantics.md 5.c): advance shifts every slot
// unless the front holds an instruction that commit does not complete this
// cycle; a push in cycle T sets nextInsertCycle = T + issueLat and every
// stalled cycle moves it one later; canInsert is now >= nextInsertCycle.
// Trial key (OP_LAT, ISSUE_LAT): (1,1), (3,1), (9,9), (2,4), (4,2), (1,3).
// Stimulus, drawn on the falling edge from the DUT's outputs: a push with
// probability 2/3 whenever insert_ready and the front is free or completes,
// complete with probability 1/3 while the front is occupied. Every cycle the
// bench compares stalled, front_tag (while stalled) and insert_ready with the
// model, and each trial must see at least 200 completes and 200 stalled
// cycles; a trial with ISSUE_LAT > OP_LAT must also see a stalled cycle with
// insert_ready low.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fu_pipeline_tb
module fu_pipeline_tb;
    import pipeline_pkg::*;

    localparam int TRIALS = 6;
    localparam int OP_LATS [TRIALS] = '{1, 3, 9, 2, 4, 1};
    localparam int ISSUE_LATS [TRIALS] = '{1, 1, 9, 4, 2, 3};
    localparam int CYCLES = 4000;

    logic clk = 1'b0;
    logic n_rst = 1'b0;
    int cycle = 0;
    int errors = 0;
    int completes [TRIALS];
    int stalled_cycles [TRIALS];
    int blocked_cycles [TRIALS]; // stalled with insert_ready low

    always #5 clk = !clk;

    always @(posedge clk) begin
        cycle <= cycle + 1;
    end

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        localparam int OP_LAT = OP_LATS[trial];
        localparam int ISSUE_LAT = ISSUE_LATS[trial];

        logic push = 1'b0;
        tag_t push_tag = '0;
        logic complete = 1'b0;
        logic stalled;
        tag_t front_tag;
        logic insert_ready;

        fu_pipeline #(
            .OP_LAT(OP_LAT),
            .ISSUE_LAT(ISSUE_LAT)
        ) dut (
            .clk(clk),
            .n_rst(n_rst),
            .push(push),
            .push_tag(push_tag),
            .complete(complete),
            .stalled(stalled),
            .front_tag(front_tag),
            .next_front_tag(),
            .insert_ready(insert_ready)
        );

        logic model_valid [OP_LAT];
        tag_t model_tag [OP_LAT];
        int next_insert = 0;

        always @(negedge clk) begin
            logic completing;
            completing = n_rst && stalled && $urandom_range(2) == 0;
            complete <= completing;
            push <= n_rst && insert_ready && (!stalled || completing) && $urandom_range(2) != 0;
            push_tag <= tag_t'($urandom());
        end

        always @(posedge clk) begin
            if (!n_rst) begin
                for (int slot = 0; slot < OP_LAT; slot++) begin
                    model_valid[slot] = 1'b0;
                end
                next_insert = 0;
                completes[trial] = 0;
                stalled_cycles[trial] = 0;
                blocked_cycles[trial] = 0;
            end
            else begin
                logic advance;
                if (stalled !== model_valid[OP_LAT-1] || (stalled && front_tag !== model_tag[OP_LAT-1]) ||
                        insert_ready !== (next_insert <= cycle)) begin
                    $error("fu_pipeline_tb: trial %0d cycle %0d: stalled %0d/%0d front %h/%h insert_ready %0d/%0d",
                        trial, cycle, stalled, model_valid[OP_LAT-1], front_tag, model_tag[OP_LAT-1], insert_ready,
                        next_insert <= cycle);
                    errors++;
                end
                if (stalled) begin
                    stalled_cycles[trial]++;
                    if (!insert_ready) begin
                        blocked_cycles[trial]++;
                    end
                end
                if (complete) begin
                    completes[trial]++;
                end
                advance = !model_valid[OP_LAT-1] || complete;
                if (push) begin
                    next_insert = cycle + ISSUE_LAT;
                end
                else if (!advance) begin
                    next_insert++;
                end
                if (advance) begin
                    for (int slot = OP_LAT - 1; slot > 0; slot--) begin
                        model_valid[slot] = model_valid[slot - 1];
                        model_tag[slot] = model_tag[slot - 1];
                    end
                    model_valid[0] = push;
                    model_tag[0] = push_tag;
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
            $display("fu_pipeline_tb: trial %0d: %0d completes, %0d stalled cycles, %0d blocked", trial,
                completes[trial], stalled_cycles[trial], blocked_cycles[trial]);
            if (completes[trial] < 200 || stalled_cycles[trial] < 200 ||
                    (ISSUE_LATS[trial] > OP_LATS[trial] && blocked_cycles[trial] == 0)) begin
                $error("fu_pipeline_tb: trial %0d lacks coverage", trial);
                errors++;
            end
        end
        if (errors != 0) begin
            $fatal(1, "fu_pipeline_tb: %0d errors", errors);
        end
        $display("fu_pipeline_tb: PASS");
        $finish;
    end
endmodule
