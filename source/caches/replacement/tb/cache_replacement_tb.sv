`timescale 1ns/1ps
`include "cache_replacement_pkg.vh"

// Two simultaneous lookups exercise independent sets. A timestamp model
// orders each subtree by its last access, or by insertion for FIFO. Each
// trial also checks reset, holes after invalidation and idle cycles.
// Run: make sim source/caches/replacement/component.toml BENCH=cache_replacement_tb
module cache_replacement_tb;
    import cache_replacement_pkg::*;

    // Trials 0..15 cross the four policies with 1, 2, 4 and 8 ways.
    // Trials 16..19 cover [4], [8], [2,8] and [4,8] respectively.
    localparam int TRIALS = 20;
    wire [TRIALS-1:0] done;
    logic clk = 0;
    always #5 clk = !clk;

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        localparam int WAYS = trial < 16 ? 1 << (trial % 4) : (trial == 16 ? 4 : 8);
        localparam int WAY_W = WAYS > 1 ? $clog2(WAYS) : 1;
        localparam policy_t POLICY = trial < 16 ? policy_t'(trial / 4) : TREE_PLRU;
        localparam int LEVELS = trial < 16 ? 0 : (trial == 16 ? 4 : 8 + 2 * (trial - 17));
        localparam int SEED = 44257 + trial;
        typedef logic [WAY_W-1:0] way_t;
        logic n_rst = 0;
        logic finished = 0;
        logic [1:0][WAYS-1:0] valid_ways = '0;
        wire [1:0][WAY_W-1:0] victim;
        update_t kind = IDLE;
        logic set_index = 0;
        way_t way = '0;
        int stamp[2][WAYS];
        logic [15:0] stream;
        assign done[trial] = finished;

        cache_replacement #(
            .WAYS(WAYS), .PORTS(2), .POLICY(POLICY), .LEVELS(LEVELS), .SEED(SEED)
        ) dut (
            .clk(clk), .n_rst(n_rst), .lookup_set(2'b10), .valid_ways(valid_ways),
            .victim_way(victim), .update_kind(kind), .update_set(set_index), .update_way(way)
        );

        function automatic int expected(input int port);
            int first;
            int span;
            int oldest;
            int recent;
            int winner;
            for (int i = 0; i < WAYS; i++) begin
                if (!valid_ways[port][i]) begin
                    return i;
                end
            end
            if (POLICY == RANDOM) begin
                return int'(stream) % WAYS;
            end
            first = 0;
            span = WAYS;
            while (span > 1) begin
                // Compare timestamps directly over the leaves in each child.
                // Only the binary and mixed trees have intermediate levels.
                int width;
                width = 1;
                if (POLICY == TREE_PLRU && LEVELS == 0) begin
                    width = span / 2;
                end
                else if (trial >= 18 && span == WAYS) begin
                    width = trial == 18 ? 4 : 2;
                end
                oldest = 32'h7fffffff;
                winner = first;
                for (int start = first; start < first + span; start += width) begin
                    recent = 0;
                    for (int i = start; i < start + width; i++) begin
                        if (stamp[port][i] > recent) begin
                            recent = stamp[port][i];
                        end
                    end
                    if (recent < oldest) begin
                        oldest = recent;
                        winner = start;
                    end
                end
                first = winner;
                span = width;
            end
            return first;
        endfunction

        initial begin
            repeat (2) begin
                @(negedge clk);
            end
            repeat (2) begin
                stream = 16'(SEED);
                valid_ways = '0;
                n_rst = 1;
                #1;
                for (int step = 1; step <= 500; step++) begin
                    for (int port = 0; port < 2; port++) begin
                        assert (int'(victim[port]) == expected(port))
                        else begin
                            $fatal(1, "trial %0d step %0d set %0d expected way %0d got %0d",
                                trial, step, port, expected(port), victim[port]);
                        end
                    end
                    set_index = 1'(step);
                    way = victim[set_index];
                    kind = INSERT;
                    if (&valid_ways[set_index]) begin
                        case (step % 7)
                            0: begin
                                kind = INVALIDATE;
                                way = way_t'($urandom_range(WAYS - 1, 0));
                            end

                            1, 2, 3: begin
                                kind = TOUCH;
                                way = way_t'($urandom_range(WAYS - 1, 0));
                            end

                            4: begin
                                kind = IDLE;
                            end

                            default: begin
                                kind = INSERT;
                            end
                        endcase
                    end
                    @(negedge clk);
                    if (kind == INSERT) begin
                        stamp[set_index][way] = step;
                        valid_ways[set_index][way] = 1'b1;
                        stream = (stream >> 1) ^ (stream[0] ? 16'hb400 : 16'b0);
                    end
                    else if (kind == TOUCH && POLICY != FIFO) begin
                        stamp[set_index][way] = step;
                    end
                    else if (kind == INVALIDATE) begin
                        valid_ways[set_index][way] = 1'b0;
                    end
                    #1;
                end
                n_rst = 0;
                @(negedge clk);
            end
            finished = 1;
        end
    end

    initial begin
        wait (&done);
        $display("PASS cache_replacement_tb: %0d trials including TREE_PLRU, LRU, FIFO and RANDOM", TRIALS);
        $finish;
    end
endmodule
