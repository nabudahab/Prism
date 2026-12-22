// Line locks: a lock held across the holder's own line read; a relock of the
// same line and of another line after one tile cycle low; a lock dropped
// before its grant and raised again on another line; a granted lock followed
// by more ungranted locks than the bridge's four-bit epoch counts; and a
// lookup that arrives while a lock waits for a grant the fabric withholds. The tile-side
// monitor checks on every tile edge that a lock the tile sees granted is in
// effect at the fabric on the same line. Checks that each relock reaches the
// fabric as a fall and a rise, that a held lock's own read completes, and
// that a lookup is answered while the lock waits.
// Run: make sim source/soc/component.toml BENCH=tile_fabric_cdc_tb

        localparam logic [31:0] LINE_A = RAM | 32'h180;
        localparam logic [31:0] LINE_B = RAM | 32'h2a0;

        initial begin : stimulus
            int falls_before;
            int rises_before;
            int relocks;
            snoop_response_t response;
            beat_t [LINE_BEATS-1:0] line;
            relocks = 0;
            if (selected()) begin
                for (int run = 0; run < RUNS; run++) begin
                    configure(run);
                    lock_needed = run % 4 + 1;

                    // The holder's own line read runs under its lock.
                    tile_lock(LINE_A | 32'h4);
                    @(negedge tile_clk);
                    tile_line_read(COHERENT_READ_EXCLUSIVE, LINE_A);
                    tile_unlock();

                    // Relock the same line, then another, one tile cycle low.
                    for (int target = 0; target < 2; target++) begin
                        tile_lock(LINE_A);
                        repeat (run % 3) begin
                            @(negedge tile_clk);
                        end
                        @(negedge clk);
                        falls_before = lock_falls;
                        rises_before = lock_rises;
                        tile_unlock();
                        tile_lock(target == 0 ? LINE_A : LINE_B);
                        check(lock_falls == falls_before + 1 && lock_rises == rises_before + 1,
                            $sformatf("relock reached the fabric as %0d falls and %0d rises", lock_falls - falls_before,
                                lock_rises - rises_before));
                        tile_unlock();
                        relocks++;
                    end

                    // A lock dropped before its grant, then raised on another line.
                    lock_needed = 40;
                    @(negedge tile_clk);
                    tile_coherent.lock = 1'b1;
                    tile_coherent.lock_address = LINE_A;
                    repeat (4) begin
                        @(negedge tile_clk);
                        check(tile_coherent.lock_wait, "lock granted before the fabric granted it");
                    end
                    tile_coherent.lock = 1'b0;
                    @(negedge tile_clk);
                    lock_needed = 2;
                    tile_lock(LINE_B);
                    tile_unlock();

                    // The grant of LINE_B's lock must not serve a later lock
                    // whose epoch wraps back to the granted one.
                    lock_needed = 1000;
                    repeat (20) begin
                        @(negedge tile_clk);
                        tile_coherent.lock = 1'b1;
                        tile_coherent.lock_address = LINE_A;
                        repeat (3) begin
                            @(negedge tile_clk);
                            check(tile_coherent.lock_wait, "ungranted lock took an older lock's grant");
                        end
                        tile_coherent.lock = 1'b0;
                    end

                    // A lookup is answered while the lock waits for its grant.
                    @(negedge tile_clk);
                    tile_coherent.lock = 1'b1;
                    tile_coherent.lock_address = LINE_B;
                    responder_answer = SNOOP_CLEAN;
                    responder_line = {64'(run), 64'h10c4_0000_0000_0000};
                    peer_snoop(SNOOP_READ, LINE_A, 1'b0, response, line);
                    check(response == SNOOP_CLEAN && line == responder_line, "lookup answer while a lock waits");
                    check(tile_coherent.lock_wait, "waiting lock granted early");
                    lock_needed = 2;
                    tile_lock(LINE_B);
                    tile_unlock();
                    repeat (4) begin
                        @(negedge clk);
                    end
                end
                finish($sformatf("lock_rises=%0d relocks=%0d lookups=%0d", lock_rises, relocks, tile_lookups));
            end
            else begin
                done = 1'b1;
            end
        end
