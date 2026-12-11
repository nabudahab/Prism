// Resets through the bridge: both domains reset while a line read (a
// nonallocating read with COHERENT=0) and a fetch wait at the fabric; then the
// tile held in reset while the fabric runs. Checks that the bridge and the
// fabric model recover to complete fetches and beats with their own data;
// that a lookup while tile_in_reset is high gets SNOOP_MISS from the fabric
// half without reaching the tile; and that after the tile's release a lookup
// reaches the tile and returns its answer.
// Run: make sim source/soc/component.toml BENCH=tile_fabric_cdc_tb

        localparam logic [31:0] LINE_A = RAM | 32'h1c0;

        initial begin : stimulus
            snoop_response_t response;
            beat_t [LINE_BEATS-1:0] line;
            int lookups_before;
            int recoveries;
            recoveries = 0;
            if (selected()) begin
                for (int run = 0; run < RUNS; run++) begin
                    configure(run);

                    // Reset in the middle of a data beat and a fetch.
                    @(negedge clk);
                    hold_requests = 1'b1;
                    @(negedge tile_clk);
                    present(COHERENT_READ, 1'b1, 1'b0, LINE_A, '0, '1);
                    tile_bus.instruction_read = 1'b1;
                    tile_bus.instruction_address = RAM | 32'h40;
                    repeat (run % 5 + 3) begin
                        @(negedge tile_clk);
                    end
                    check(tile_bus.data_wait && tile_bus.instruction_wait, "access completed before the reset");
                    @(negedge clk);
                    hold_resets();
                    release_resets();
                    tile_fetch(RAM | 32'h48);
                    @(negedge tile_clk);
                    tile_single(1'b0, LINE_A | 32'h8, '0, '1);
                    @(negedge tile_clk);
                    tile_single(1'b1, LINE_A, 64'h0123_4567_89ab_cdef, 8'h3c);
                    recoveries++;

                    // The tile held in reset: the fabric half answers lookups itself.
                    @(negedge clk);
                    hold_resets();
                    repeat (3) begin
                        @(negedge clk);
                    end
                    n_rst = 1'b1;
                    repeat (4) begin
                        @(negedge clk);
                    end
                    check(tile_in_reset, "tile_in_reset low while the tile is in reset");
                    lookups_before = tile_lookups;
                    responder_answer = SNOOP_DIRTY;
                    peer_snoop(SNOOP_READ, LINE_A, 1'b0, response, line);
                    check(response == SNOOP_MISS && tile_lookups == lookups_before,
                        $sformatf("lookup during tile reset answered %0d", int'(response)));
                    @(negedge tile_clk);
                    tile_n_rst = 1'b1;
                    while (tile_in_reset) begin
                        @(negedge clk);
                    end
                    responder_answer = SNOOP_CLEAN;
                    responder_line = {64'(run), 64'h5eed_0000_0000_0000};
                    peer_snoop(SNOOP_READ, LINE_A, 1'b0, response, line);
                    check(response == (COHERENT ? SNOOP_CLEAN : SNOOP_MISS) &&
                        tile_lookups == lookups_before + (COHERENT ? 1 : 0),
                        $sformatf("lookup after the tile's release answered %0d", int'(response)));
                    @(negedge tile_clk);
                    tile_single(1'b0, LINE_A, '0, '1);
                end
                finish($sformatf("recoveries=%0d lookups=%0d", recoveries, tile_lookups));
            end
            else begin
                done = 1'b1;
            end
        end
