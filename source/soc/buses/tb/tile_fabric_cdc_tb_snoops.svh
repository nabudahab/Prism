// Peer snoops against an idle tile, right after a tile completion, against a
// waiting request the tile keeps, and against a waiting request the tile
// withdraws or replaces on its answer edge or in the cycle after
// SNOOP_WRITE_FAILED. The fabric model withholds the
// tile's completions while hold_requests is set. Checks each answer and line
// at the fabric, that SNOOP_WRITE_FAILED reaches the tile once after a
// SNOOP_DIRTY answer, that a completion reaches the tile before a snoop the
// fabric sent after it, that a kept request completes with its own data,
// that a replaced upgrade or write-back runs as the exclusive read that
// replaced it and never itself, and that a withdrawn read never reaches the fabric
// again while a later read returns its own data.
// Run: make sim source/soc/component.toml BENCH=tile_fabric_cdc_tb

        localparam logic [31:0] LINE_A = RAM | 32'h100;
        localparam logic [31:0] LINE_B = RAM | 32'h220;
        localparam logic [31:0] LINE_C = RAM | 32'h340;

        // Wait on falling clk edges until the fabric model sees request.
        task automatic await_fabric_request(input coherent_request_t request, input logic [31:0] address);
            int edges;
            edges = 0;
            @(negedge clk);
            while (!(fabric_coherent.request == request && fabric_bus.data_address == address)) begin
                @(negedge clk);
                edges++;
                check(edges <= TIMEOUT_EDGES, $sformatf("request %0d for %08x never reached the fabric",
                    int'(request), address));
            end
        endtask

        // Answer the next lookup from the case: wait for the command, then on
        // one falling edge present the answer and the tile's new request.
        task automatic answer_and_present(input snoop_response_t answer, input coherent_request_t request,
            input logic read, input logic [31:0] address);
            int edges;
            edges = 0;
            @(negedge tile_clk);
            while (!(tile_coherent.snoop_command inside {SNOOP_READ, SNOOP_INVALIDATE})) begin
                @(negedge tile_clk);
                edges++;
                check(edges <= TIMEOUT_EDGES, "lookup never reached the tile");
            end
            @(negedge tile_clk);
            tile_coherent.snoop_response = answer;
            tile_coherent.snoop_line = responder_line;
            present(request, read, 1'b0, address, '0, '1);
            while (tile_coherent.snoop_command != SNOOP_NONE) begin
                @(negedge tile_clk);
            end
            tile_coherent.snoop_response = SNOOP_PENDING;
        endtask

        // The exclusive read of LINE_A that replaces a waiting request is
        // already presented; run both beats and check that nothing else ran.
        task automatic finish_replacing_read(input int upgrades_before, input int beats_before);
            beat_t result;
            logic error;
            logic shared;
            await_completion(1'b0, "replacing read low beat", result, error, shared);
            check(!error && result == storage[LINE_A[10:3]], "replacing read low beat data");
            tile_line_open = 1'b1;
            present(COHERENT_READ_EXCLUSIVE, 1'b1, 1'b0, LINE_A | 32'h8, '0, '1);
            await_completion(1'b0, "replacing read high beat", result, error, shared);
            tile_line_open = 1'b0;
            idle_data();
            check(!error && result == storage[LINE_A[10:3] | 8'h1], "replacing read high beat data");
            check(fabric_upgrades == upgrades_before && fabric_beats == beats_before + 2,
                "replaced request ran at the fabric");
        endtask

        initial begin : stimulus
            snoop_response_t response;
            beat_t [LINE_BEATS-1:0] line;
            int beats_before;
            int upgrades_before;
            int lookups_before;
            int failures_before;
            int withdrawals;
            int kept;
            withdrawals = 0;
            kept = 0;
            if (selected()) begin
                for (int run = 0; run < RUNS; run++) begin
                    configure(run);
                    responder_delay = run % 3 + 1;

                    // Idle tile: a clean lookup, then a dirty one with a failed write.
                    responder_answer = SNOOP_CLEAN;
                    responder_line = {64'(run), 64'hc1ea_0000_0000_0000};
                    peer_snoop(SNOOP_READ, LINE_A, 1'b0, response, line);
                    check(response == SNOOP_CLEAN && line == responder_line, "clean lookup answer");
                    check(lookup_address == LINE_A, "lookup address at the tile");
                    failures_before = tile_write_failures;
                    responder_answer = SNOOP_DIRTY;
                    responder_line = ~responder_line;
                    peer_snoop(SNOOP_INVALIDATE, LINE_B, 1'b1, response, line);
                    check(response == SNOOP_DIRTY && line == responder_line, "dirty lookup answer");
                    repeat (8) begin
                        @(negedge tile_clk);
                    end
                    check(tile_write_failures == failures_before + 1, "SNOOP_WRITE_FAILED reached the tile other than once");

                    // A snoop sent after a completion reaches the tile after it.
                    responder_answer = SNOOP_MISS;
                    lookups_before = tile_lookups;
                    beats_before = tile_beats;
                    @(negedge tile_clk);
                    fork
                        tile_single(1'b0, LINE_C, '0, '1);
                        begin
                            @(negedge clk);
                            while (!completed_last) begin
                                @(negedge clk);
                            end
                            peer_snoop(SNOOP_READ, LINE_A, 1'b0, response, line);
                        end
                    join
                    check(tile_lookups == lookups_before + 1 && beats_at_lookup == beats_before + 1,
                        "lookup reached the tile before the completion sent ahead of it");

                    // A waiting request the tile keeps across a lookup.
                    @(negedge clk);
                    hold_requests = 1'b1;
                    @(negedge tile_clk);
                    fork
                        tile_line_read(COHERENT_READ, LINE_B);
                        begin
                            await_fabric_request(COHERENT_READ, LINE_B);
                            peer_snoop(SNOOP_INVALIDATE, LINE_C, 1'b0, response, line);
                            check(response == SNOOP_MISS, "kept request: lookup answer");
                            hold_requests = 1'b0;
                        end
                    join
                    kept++;

                    // An upgrade replaced on the answer edge by an exclusive read.
                    @(negedge clk);
                    hold_requests = 1'b1;
                    upgrades_before = fabric_upgrades;
                    beats_before = fabric_beats;
                    responder_auto = 1'b0;
                    @(negedge tile_clk);
                    present(COHERENT_UPGRADE, 1'b0, 1'b0, LINE_A, '0, '0);
                    fork
                        begin
                            await_fabric_request(COHERENT_UPGRADE, LINE_A);
                            peer_snoop(SNOOP_INVALIDATE, LINE_A, 1'b0, response, line);
                            check(response == SNOOP_CLEAN, "replaced upgrade: lookup answer");
                            hold_requests = 1'b0;
                        end
                        answer_and_present(SNOOP_CLEAN, COHERENT_READ_EXCLUSIVE, 1'b1, LINE_A);
                    join
                    responder_auto = 1'b1;
                    finish_replacing_read(upgrades_before, beats_before);
                    withdrawals++;

                    // An upgrade (kind 0) or a write-back (kind 1) that the tile
                    // keeps on its dirty answer and replaces once that line
                    // failed to reach memory.
                    for (int kind = 0; kind < 2; kind++) begin
                        @(negedge clk);
                        hold_requests = 1'b1;
                        upgrades_before = fabric_upgrades;
                        beats_before = fabric_beats;
                        failures_before = tile_write_failures;
                        responder_answer = SNOOP_DIRTY;
                        @(negedge tile_clk);
                        if (kind == 0) begin
                            present(COHERENT_UPGRADE, 1'b0, 1'b0, LINE_A, '0, '0);
                        end
                        else begin
                            present(COHERENT_WRITEBACK, 1'b0, 1'b1, LINE_C, '1, '1);
                        end
                        fork
                            begin
                                await_fabric_request(kind == 0 ? COHERENT_UPGRADE : COHERENT_WRITEBACK,
                                    kind == 0 ? LINE_A : LINE_C);
                                peer_snoop(SNOOP_READ, LINE_A, 1'b1, response, line);
                                check(response == SNOOP_DIRTY, "failed write: lookup answer");
                                hold_requests = 1'b0;
                            end
                            begin
                                while (tile_write_failures == failures_before) begin
                                    @(negedge tile_clk);
                                end
                                @(negedge tile_clk);
                                present(COHERENT_READ_EXCLUSIVE, 1'b1, 1'b0, LINE_A, '0, '1);
                            end
                        join
                        finish_replacing_read(upgrades_before, beats_before);
                        withdrawals++;
                    end
                    responder_answer = SNOOP_MISS;

                    // A read withdrawn on the answer edge never runs.
                    @(negedge clk);
                    hold_requests = 1'b1;
                    beats_before = fabric_beats;
                    responder_auto = 1'b0;
                    @(negedge tile_clk);
                    present(COHERENT_READ_EXCLUSIVE, 1'b1, 1'b0, LINE_B, '0, '1);
                    fork
                        begin
                            await_fabric_request(COHERENT_READ_EXCLUSIVE, LINE_B);
                            peer_snoop(SNOOP_INVALIDATE, LINE_B, 1'b0, response, line);
                            check(response == SNOOP_MISS, "withdrawn read: lookup answer");
                            hold_requests = 1'b0;
                        end
                        answer_and_present(SNOOP_MISS, COHERENT_NONE, 1'b0, '0);
                    join
                    responder_auto = 1'b1;
                    repeat (12) begin
                        @(negedge clk);
                        check(!data_present, "withdrawn read reached the fabric");
                    end
                    check(fabric_beats == beats_before, "withdrawn read ran at the fabric");
                    @(negedge tile_clk);
                    tile_single(1'b0, LINE_C | 32'h8, '0, '1);
                    withdrawals++;
                end
                finish($sformatf("lookups=%0d write_failures=%0d kept=%0d withdrawals=%0d", tile_lookups,
                    tile_write_failures, kept, withdrawals));
            end
            else begin
                done = 1'b1;
            end
        end
