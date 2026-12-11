// A stream of fetches beside a stream of nonallocating data beats: random
// reads and masked writes, one in eight to the fault region, under random
// fabric waits. Checks fetch words and errors, read data, write merges and
// errors, that each beat reaches the fabric once, and that a peer lookup gets
// the tile's answer with COHERENT=1 and SNOOP_MISS with COHERENT=0.
// Run: make sim source/soc/component.toml BENCH=tile_fabric_cdc_tb

        localparam int FETCHES = 24;
        localparam int ACCESSES = 32;

        initial begin : stimulus
            int beats_before;
            int fetches_before;
            int total_beats;
            snoop_response_t response;
            beat_t [LINE_BEATS-1:0] line;
            total_beats = 0;
            if (selected()) begin
                for (int run = 0; run < RUNS; run++) begin
                    configure(run);
                    beats_before = fabric_beats;
                    fetches_before = fabric_fetches;
                    fork
                        begin
                            for (int index = 0; index < FETCHES; index++) begin
                                tile_fetch((index % 6 == 5 ? FAULT : RAM) | 32'(index * 8 + run * 64));
                            end
                        end
                        begin
                            for (int index = 0; index < ACCESSES; index++) begin
                                @(negedge tile_clk);
                                tile_single(1'($urandom_range(1, 0)), random_beat_address(),
                                    {$urandom, $urandom}, 8'($urandom_range(255, 1)));
                            end
                        end
                    join
                    check(fabric_beats == beats_before + ACCESSES && fabric_fetches == fetches_before + FETCHES,
                        $sformatf("fabric ran %0d beats and %0d fetches", fabric_beats - beats_before,
                            fabric_fetches - fetches_before));
                    total_beats += ACCESSES;

                    responder_answer = SNOOP_CLEAN;
                    responder_line = {64'h1111_2222_3333_4444, 64'h5555_6666_7777_8888};
                    peer_snoop(SNOOP_READ, RAM | 32'h40, 1'b0, response, line);
                    check(response == (COHERENT ? SNOOP_CLEAN : SNOOP_MISS) && (!COHERENT || line == responder_line),
                        $sformatf("peer lookup answered %0d", int'(response)));
                end
                finish($sformatf("beats=%0d lookups=%0d", total_beats, tile_lookups));
            end
            else begin
                done = 1'b1;
            end
        end
