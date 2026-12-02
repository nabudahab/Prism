// A dcache with blocking stores receives delayed RAM beats. Subword, conflict and probe
// traffic checks synchronous lookup, repair and maintenance.
// Run: make sim source/caches/probed_data/component.toml BENCH=dcache_tb

        logic done = 1'b0;
        logic skipped = 1'b0;
        logic clk = 0;
        logic n_rst = 0;
        always #5 clk = !clk;
        dcache_if request();
        cache_fabric_if bus();
        coherent_bus_if coherent();
        assign coherent.shared = 1'b0;
        assign coherent.upgrade_wait = 1'b0;
        assign coherent.lock_wait = 1'b0;
        assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
        assign coherent.snoop_address = '0;
        dcache #(.STORE_QUEUE_SIZE(0)) DUT(clk, n_rst, request, bus, coherent);
        // Test addresses below are byte offsets into the selected cacheable RAM.
        localparam word_t RAM_BASE = memory_map_pkg::RAM_BASE;
        localparam int LINE_BYTES = 1 << (DBLK_W + DBYT_W);
        localparam int SET_STRIDE = NUM_SETS * LINE_BYTES;
        // Tags 8..15 separate subword/miss trials from the low-tag eviction probes.
        localparam word_t LINE_A = 8 * SET_STRIDE;
        localparam word_t LAST_SET = (NUM_SETS - 1) * LINE_BYTES;
        localparam word_t LAST_LINE = LINE_A + SET_STRIDE + LAST_SET;
        localparam word_t ISOLATED_LINE = LINE_A + 4 * SET_STRIDE;
        localparam bit FITS = 16 * SET_STRIDE_BYTES <= CACHEABLE_BYTES;
        localparam int MODEL_WORDS = FITS ? int'(16 * SET_STRIDE_BYTES / 4) : 4;
        word_t memory[0:MODEL_WORDS-1];
        word_t expected[0:MODEL_WORDS-1];
        int reads = 0;
        int writes = 0;
        int age = 0;
        int delay_cycles = 2;
        int prefetched_writebacks = 0;
        int prepared_writebacks = 0;
        logic pending = 0;
        logic saved_write;
        word_t saved_address;
        beat_t saved_data;
        wire active = accesses.bus.data_read || accesses.bus.data_write;
        assign accesses.bus.data_wait = ZERO_WAIT ? !active : !pending || age < delay_cycles;
        assign accesses.bus.data_error = 1'b0;
        // The model withdraws read data with its accepted request.
        // Cache array registers must capture the completed beat at that edge.
        assign accesses.bus.data_read_data = active
        ? {memory[((accesses.bus.data_address - RAM_BASE) >> 2)+1], memory[(accesses.bus.data_address - RAM_BASE) >> 2]}
        : 64'hbad1_bad1_bad1_bad1;
        // The completed HIGH refill beat must expose a resident hit immediately
        // after the edge, without a separate response-buffer cycle. Ignore the
        // isolated-miss test's deliberately perturbed live address.
        always @(posedge clk) begin
            if (n_rst && accesses.bus.data_read && !accesses.bus.data_wait &&
                accesses.bus.data_address[3] && accesses.request.address[31:4] == accesses.bus.data_address[31:4]) begin
                #1;
                assert (accesses.request.hit)
                else begin
                    $fatal(1, "Completed refill added a turnaround bubble");
                end
            end
        end

        // A clean victim launches its refill on the miss-capture edge. A dirty
        // victim saves both beats before its write-back starts: one
        // preparation edge when the port already holds its low beat, two otherwise.
        always @(posedge clk) begin
            if (n_rst && accesses.DUT.capture_line) begin
                if (!accesses.DUT.start_dirty) begin
                    #1;
                    assert (accesses.DUT.state == DCACHE_FILL_LOW && accesses.bus.data_read)
                    else begin
                        $fatal(1, "Clean-victim miss delayed its first refill beat");
                    end
                end
                else begin
                    int preparation;
                    if (accesses.DUT.miss_writeback_ready) begin
                        prefetched_writebacks++;
                        preparation = 1;
                    end
                    else begin
                        prepared_writebacks++;
                        preparation = 2;
                    end
                    for (int edge_index = 0; edge_index < preparation; edge_index++) begin
                        if (edge_index > 0) begin
                            @(posedge clk);
                        end
                        #1;
                        assert (accesses.DUT.state == DCACHE_WB_READ && !active)
                        else begin
                            $fatal(1, "Dirty victim launched before saving both beats");
                        end
                    end
                    @(posedge clk);
                    #1;
                    assert (accesses.DUT.state == DCACHE_WB_LOW && accesses.bus.data_write)
                    else begin
                        $fatal(1, "Dirty victim needed more than %0d preparation edges", preparation);
                    end
                end
            end
        end

        word_t flush_expected_address;
        word_t [3:0] flush_expected_data;
        logic [NUM_SETS-1:0][1:0] flushed_ways;
        int flush_captures;
        int flush_writes;
        int flush_beats;
        always @(posedge clk or negedge n_rst) begin : check_flush_capture
            if (!n_rst) begin
                flush_expected_address <= '0;
                flush_expected_data <= '0;
                flushed_ways <= '0;
                flush_captures <= 0;
                flush_writes <= 0;
                flush_beats <= 0;
            end
            else if (accesses.DUT.capture_flush) begin
                assert (flush_captures == 0 || flush_beats == 2)
                else begin
                    $fatal(1, "Replaced flush context before both beats completed");
                end

                flush_expected_address <= {
                    accesses.DUT.cache[accesses.DUT.flush_idx].frames[accesses.DUT.next_flush_way].tag, accesses.DUT.flush_idx, 4'b0};
                flush_expected_data <= accesses.DUT.cache[accesses.DUT.flush_idx].frames[accesses.DUT.next_flush_way].data;
                flushed_ways[accesses.DUT.flush_idx][accesses.DUT.next_flush_way] <= 1;
                flush_captures <= flush_captures + 1;
                flush_beats <= 0;
            end
            else if (accesses.DUT.flushing && accesses.bus.data_write) begin
                assert (flush_captures > 0 &&
                    accesses.bus.data_address == {flush_expected_address[31:4], accesses.DUT.beat_high, 3'b0} &&
                    accesses.bus.data_write_data == {flush_expected_data[{accesses.DUT.beat_high, 1'b1}],
                    flush_expected_data[{accesses.DUT.beat_high, 1'b0}]})
                else begin
                    $fatal(1, "Flush bus does not match captured line address/data");
                end

                if (!accesses.bus.data_wait) begin
                    assert (flush_beats == (accesses.DUT.beat_high ? 1 : 0))
                    else begin
                        $fatal(1, "Duplicate or reordered flush beat");
                    end

                    flush_writes <= flush_writes + 1;
                    flush_beats <= flush_beats + 1;
                end
            end
        end

        // The registered beat must remain aligned with the controller state,
        // including the first request on a miss and each accepted beat transition.
        always @(negedge clk) begin
            if (n_rst) begin
                assert (accesses.bus.data_read == ((accesses.DUT.state inside {DCACHE_FILL_LOW, DCACHE_FILL_HIGH})) &&
                    accesses.bus.data_write == ((accesses.DUT.state inside {DCACHE_WB_LOW, DCACHE_WB_HIGH})) &&
                    !(accesses.bus.data_read && accesses.bus.data_write) && accesses.bus.data_mask == 8'hff)
                else begin
                    $fatal(1, "Registered request controls/mask lost state alignment");
                end
            end
        end

        always @(posedge clk) begin
            if (n_rst) begin
                if (pending || (ZERO_WAIT && active)) begin
                    assert (ZERO_WAIT || (active && accesses.bus.data_address == saved_address &&
                        accesses.bus.data_write == saved_write && (!saved_write || accesses.bus.data_write_data == saved_data)))
                    else begin
                        $fatal(1, "Cache changed an unaccepted beat");
                    end

                    if (!accesses.bus.data_wait) begin
                        assert (accesses.bus.data_address[2:0] == 0)
                        else begin
                            $fatal(1, "Unaligned 64-bit beat");
                        end

                        if (accesses.bus.data_write) begin
                            assert (accesses.bus.data_address[3] == (writes % 2 != 0))
                            else begin
                                $fatal(1, "Writeback beat order");
                            end

                            memory[(accesses.bus.data_address - RAM_BASE) >> 2] <= accesses.bus.data_write_data[31:0];
                            memory[((accesses.bus.data_address - RAM_BASE) >> 2)+1] <= accesses.bus.data_write_data[63:32];
                            writes++;
                        end
                        else begin
                            assert (accesses.bus.data_address[3] == (reads % 2 != 0))
                            else begin
                                $fatal(1, "Refill beat order");
                            end

                            reads++;
                        end
                        pending <= 0;
                        delay_cycles <= delay_cycles == 2 ? 7 : 2;
                    end
                    else begin
                        age <= age + 1;
                    end
                end
                else if (active) begin
                    pending <= 1;
                    age <= 0;
                    saved_write <= accesses.bus.data_write;
                    saved_address <= accesses.bus.data_address;
                    saved_data <= accesses.bus.data_write_data;
                end
            end
        end

        task automatic probe(input word_t address);
            @(negedge clk);
            accesses.request.probe_address = RAM_BASE + (address);
            accesses.request.probe_accept = 1;
            @(posedge clk);
            #1;
            accesses.request.probe_accept = 0;
        endtask

        task automatic access(input word_t address,
            input access_size_t size,
            input bit write_access,
            input word_t value,
            input bit miss);
            int before_reads;
            int bytes;
            int cycles;
            word_t wanted;
            bit needs_upgrade;
            before_reads = reads;
            probe(address);
            accesses.request.address = RAM_BASE + (address);
            accesses.request.size = size;
            accesses.request.write_data = value;
            accesses.request.write_enable = write_access;
            accesses.request.read_enable = !write_access;
            #1;
            needs_upgrade = 0;
            needs_upgrade = write_access && |(accesses.DUT.resident & ~accesses.DUT.hit);
            assert (accesses.request.hit == !(miss || needs_upgrade))
            else begin
                $fatal(1, "MEM completion must use the held tag comparison and store ownership");
            end

            cycles = 0;
            do begin
                @(posedge clk);
                cycles++;
            end
            while (!accesses.request.hit);
            if (!miss && !needs_upgrade) begin
                assert (cycles == 1)
                else begin
                    $fatal(1, "Resident access stalled for %0d cycles", cycles-1);
                end
            end

            bytes = size == ACCESS_BYTE ? 1 : size == ACCESS_HALF ? 2 : 4;
            wanted = expected[address >> 2] >> (8*address[1:0]);
            if (size == ACCESS_BYTE) begin
                wanted &= 32'hff;
            end

            if (size == ACCESS_HALF) begin
                wanted &= 32'hffff;
            end

            if (!write_access) begin
                assert (accesses.request.read_data == wanted)
                else begin
                    $fatal(1, "Read mismatch at %x", address);
                end
            end
            else begin
                for (int b = 0; b < bytes; b++) begin
                    expected[address >> 2][8*(int'(address[1:0])+b) +: 8] = value[8*b +: 8];
                end
            end

            assert (reads - before_reads == (miss ? 2 : 0))
            else begin
                $fatal(1, "Expected %0d refill beats at %x, got %0d", miss ? 2 : 0, address, reads-before_reads);
            end

            @(negedge clk);
            accesses.request.read_enable = 0;
            accesses.request.write_enable = 0;
        endtask

        // Accept an EX probe at the very edge that completes the older MEM
        // access. Store-to-load forwarding preserves the same-word hit schedule.
        task automatic consecutive_hits;
            int before_reads;
            before_reads = reads;
            probe((LINE_A + 9));
            accesses.request.write_enable = 1;
            accesses.request.address = RAM_BASE + ((LINE_A + 9));
            accesses.request.size = ACCESS_BYTE;
            accesses.request.write_data = 32'habcdef91;
            #1;
            assert (accesses.request.hit)
            else begin
                $fatal(1, "Byte store must hit in MEM");
            end

            probe((LINE_A + 14)); // Completes byte store and accepts halfword store together.
            expected[(LINE_A + 9) >> 2][15:8] = 8'h91;
            accesses.request.address = RAM_BASE + ((LINE_A + 14));
            accesses.request.size = ACCESS_HALF;
            accesses.request.write_data = 32'h1234beef;
            #1;
            assert (accesses.request.hit)
            else begin
                $fatal(1, "Halfword store must hit in MEM");
            end

            probe((LINE_A + 14)); // Younger load sees the older store's edge update.
            expected[(LINE_A + 14) >> 2][31:16] = 16'hbeef;
            accesses.request.write_enable = 0;
            accesses.request.read_enable = 1;
            accesses.request.size = ACCESS_HALF;
            #1;
            assert (accesses.request.hit && accesses.request.read_data == 32'hbeef)
            else begin
                $fatal(1, "Overlapped store/load returned stale data");
            end

            probe((LINE_A + 8));
            accesses.request.address = RAM_BASE + ((LINE_A + 8));
            accesses.request.size = ACCESS_WORD;
            #1;
            assert (accesses.request.hit && accesses.request.read_data == expected[(LINE_A + 8) >> 2])
            else begin
                $fatal(1, "Overlapped load used wrong word");
            end

            @(posedge clk);
            assert (reads == before_reads)
            else begin
                $fatal(1, "Consecutive hits refilled");
            end

            @(negedge clk);
            accesses.request.read_enable = 0;
            repeat (3) begin
                @(negedge clk);
            end

            assert (!accesses.request.hit && !active)
            else begin
                $fatal(1, "Duplicate request after completion");
            end
        endtask

        // Probe fields may change freely without acceptance. The MEM snapshot
        // keeps its word and tag matches while the shared read port serves
        // background work.
        task automatic synchronous_reads;
            word_t captured;
            logic [1:0] captured_matches;
            daddr_t line;
            bit found;
            probe(LINE_A);
            accesses.request.address = RAM_BASE + LINE_A;
            #1;
            captured = accesses.DUT.selected_word;
            captured_matches = accesses.DUT.probe_matches;
            line = daddr_t'(RAM_BASE + LINE_A);
            found = 0;
            for (int way = 0; way < 2; way++) begin
                if (frame_valid(accesses.DUT.cache[line.idx].frames[way]) && captured_matches[way] &&
                        accesses.DUT.cache[line.idx].frames[way].tag == line.tag) begin
                    found = captured == expected[LINE_A >> 2];
                end
            end
            assert (found)
            else begin
                $fatal(1, "Probe edge did not capture the addressed word");
            end
            for (int word_idx = 1; word_idx < 4; word_idx++) begin
                @(negedge clk);
                accesses.request.probe_address = RAM_BASE + LINE_A + 32'(4 * word_idx);
                #1;
                assert (accesses.DUT.selected_word === captured && accesses.DUT.probe_matches === captured_matches)
                else begin
                    $fatal(1, "Unaccepted address changed synchronous read data");
                end
                @(posedge clk);
                #1;
                assert (accesses.DUT.selected_word === captured && accesses.DUT.probe_matches === captured_matches)
                else begin
                    $fatal(1, "Disabled probe overwrote captured read data");
                end
            end
        endtask

        // The younger probe reads an upper beat while the older store writes.
        // Its dirty victim needs a separate low-beat read before writeback.
        task automatic writeback_probe_collision;
            word_t first;
            word_t second;
            word_t third;
            word_t other;
            first = LINE_A + LINE_BYTES;
            second = first + SET_STRIDE;
            third = second + SET_STRIDE + 8;
            other = LINE_A + 2 * LINE_BYTES;
            access(first, ACCESS_WORD, 1, 32'h10203040, 1);
            access(second, ACCESS_WORD, 1, 32'h50607080, 1);
            access(other, ACCESS_WORD, 1, 32'h90a0b0c0, 1);
            probe(other);
            accesses.request.address = RAM_BASE + other;
            accesses.request.size = ACCESS_WORD;
            accesses.request.write_data = 32'h13579bdf;
            accesses.request.write_enable = 1;
            probe(third);
            expected[other >> 2] = 32'h13579bdf;
            accesses.request.address = RAM_BASE + third;
            accesses.request.write_enable = 0;
            accesses.request.read_enable = 1;
            @(posedge clk);
            #1;
            assert (accesses.DUT.state == DCACHE_WB_READ)
            else begin
                $fatal(1, "Store/probe collision did not exercise victim preparation");
            end
            do begin
                @(negedge clk);
            end
            while (!accesses.request.hit);
            assert (accesses.request.read_data == expected[third >> 2])
            else begin
                $fatal(1, "Prepared writeback corrupted the following refill");
            end
            @(posedge clk);
            @(negedge clk);
            accesses.request.read_enable = 0;
        endtask

        // Deliberately perturb the live payload while a captured miss is busy.
        // Restore it before completion, preserving the normal hart handshake.
        // Eviction addresses, refill destination and store-byte merging must all
        // come from the captured miss throughout the delayed backend transaction.
        task automatic isolated_miss;
            probe((ISOLATED_LINE + 3));
            accesses.request.address = RAM_BASE + ((ISOLATED_LINE + 3));
            accesses.request.size = ACCESS_BYTE;
            accesses.request.write_data = 32'hdeadbe82;
            accesses.request.write_enable = 1;
            @(posedge clk);
            @(negedge clk);
            accesses.request.address = RAM_BASE + ((LINE_A + 7 * SET_STRIDE + 12));
            accesses.request.size = ACCESS_WORD;
            accesses.request.write_data = 32'hffffffff;
            accesses.request.write_enable = 0;
            accesses.request.read_enable = 1;
            do begin
                @(negedge clk);
            end
            while (!(accesses.DUT.state == DCACHE_FILL_HIGH && !accesses.bus.data_wait));
            @(posedge clk);
            @(negedge clk);
            accesses.request.address = RAM_BASE + ((ISOLATED_LINE + 3));
            accesses.request.size = ACCESS_BYTE;
            accesses.request.write_data = 32'hdeadbe82;
            accesses.request.write_enable = 1;
            accesses.request.read_enable = 0;
            #1;
            assert (accesses.request.hit && accesses.request.read_data == 32'h82)
            else begin
                $fatal(1, "Refill used live address, size or store data instead of captured miss");
            end

            @(posedge clk);
            expected[(ISOLATED_LINE + 3) >> 2][31:24] = 8'h82;
            @(negedge clk);
            accesses.request.write_enable = 0;
            access(ISOLATED_LINE, ACCESS_WORD, 0, 0, 0);
        endtask

        task automatic stalled_probe_eviction;
            int before_reads;
            // All three addresses share set 3 mod NUM_SETS. The third evicts the first.
            access((3 * LINE_BYTES), ACCESS_WORD, 1, 32'h1234abcd, 1);
            access((3 * LINE_BYTES + SET_STRIDE), ACCESS_WORD, 1, 32'h5678ef01, 1);
            probe((3 * LINE_BYTES + 2 * SET_STRIDE));
            accesses.request.address = RAM_BASE + ((3 * LINE_BYTES + 2 * SET_STRIDE));
            accesses.request.size = ACCESS_WORD;
            accesses.request.read_enable = 1;
            #1;
            assert (!accesses.request.hit)
            else begin
                $fatal(1, "Older access should miss");
            end

            // Younger EX initially hits the future victim, but is not accepted.
            accesses.request.probe_address = RAM_BASE + ((3 * LINE_BYTES));
            #1;
            assert (resident(accesses.DUT.cache, RAM_BASE + 3 * LINE_BYTES))
            else begin
                $fatal(1, "Missing initial younger hit");
            end

            @(posedge clk);
            do begin
                @(negedge clk);
                if (accesses.DUT.state != DCACHE_IDLE) begin
                    assert (!accesses.request.hit)
                    else begin
                        $fatal(1, "Younger EX hit completed older MEM miss");
                    end
                end
            end
            while (!accesses.request.hit);
            assert (accesses.request.read_data == expected[(3 * LINE_BYTES + 2 * SET_STRIDE) >> 2])
            else begin
                $fatal(1, "Older miss returned younger data");
            end

            // After refill, accept the fresh probe while completing the older MEM.
            accesses.request.probe_accept = 1;
            @(posedge clk);
            #1;
            accesses.request.probe_accept = 0;
            accesses.request.address = RAM_BASE + ((3 * LINE_BYTES));
            before_reads = reads;
            #1;
            assert (!accesses.request.hit)
            else begin
                $fatal(1, "Captured stale pre-eviction hit");
            end

            do begin
                @(posedge clk);
            end
            while (!accesses.request.hit);
            assert (accesses.request.read_data == 32'h1234abcd && reads-before_reads == 2)
            else begin
                $fatal(1, "Younger access failed to refill evicted dirty data");
            end

            @(negedge clk);
            accesses.request.read_enable = 0;

        endtask

        task automatic discarded_probe;
            logic [$bits(accesses.DUT.cache)-1:0] snapshot;
            int before_beats;
            snapshot = accesses.DUT.cache;
            before_beats = reads+writes;
            probe((LINE_A + 7 * SET_STRIDE)); // A squashed EX miss never becomes an active MEM access.
            repeat (3) begin
                @(negedge clk);
            end

            assert (!active && !accesses.request.hit && reads+writes == before_beats && accesses.DUT.cache === snapshot)
            else begin
                $fatal(1, "Discarded probe caused a cache or memory side effect");
            end

            probe((3 * LINE_BYTES)); // Same rule for a squashed hit.
            repeat (3) begin
                @(negedge clk);
            end

            assert (!active && !accesses.request.hit && accesses.DUT.cache === snapshot)
            else begin
                $fatal(1, "Discarded hit changed cache state");
            end

        endtask

        // Maintenance must publish every dirty byte without ending execution or
        // dropping the resident tags; held requests must not restart the scan.
        task automatic resumable_clean;
            int cycles;
            int completed_writes;
            @(negedge clk);
            accesses.request.clean = 1;
            cycles = 0;
            do begin
                @(negedge clk);
                #1;
                cycles++;
                assert (cycles < 2000 + SCAN_EDGES)
                else begin
                    if (!done) begin
                        $fatal(1, "Resumable clean timeout");
                    end
                end

                assert (!accesses.request.flushed && !accesses.request.hit)
                else begin
                    $fatal(1, "Clean asserted terminal halt status or hart completion");
                end
            end
            while (!accesses.request.clean_done);
            for (int i = 0; i < MODEL_WORDS; i++) begin
                assert (memory[i] == expected[i])
                else begin
                    $fatal(1, "Clean RAM mismatch at %x", i*4);
                end
            end

            completed_writes = writes;
            repeat (3) begin
                @(negedge clk);
                #1;
                assert (accesses.request.clean_done && !active && writes == completed_writes)
                else begin
                    $fatal(1, "Held clean repeated writes or lost acknowledgement");
                end
            end
            accesses.request.clean = 0;
            @(negedge clk);
            #1;
            assert (!accesses.request.clean_done && !accesses.request.flushed && accesses.DUT.state == DCACHE_IDLE)
            else begin
                $fatal(1, "Clean did not resume normal cache service");
            end
        endtask

        initial begin : run_accesses
            assert (DWAYS == 2 && LINE_BYTES == 16)
            else begin
                $fatal(1, "D-cache fixture needs the RTL's two ways and 16-byte lines");
            end
            if (!FITS) begin
                $display("SKIP: accesses: %0d sets need 16 set strides (%0d bytes) of cacheable RAM; the window holds %0d",
                    NUM_SETS, 16 * SET_STRIDE_BYTES, CACHEABLE_BYTES);
                skipped = 1'b1;
                done = 1'b1;
                disable run_accesses;
            end
            assert (((LINE_A / LINE_BYTES) % NUM_SETS) ==
                (((LINE_A + SET_STRIDE) / LINE_BYTES) % NUM_SETS) &&
                LINE_A / SET_STRIDE != (LINE_A + SET_STRIDE) / SET_STRIDE &&
                ISOLATED_LINE / LINE_BYTES != LINE_A / LINE_BYTES &&
                ISOLATED_LINE / LINE_BYTES != (LINE_A + 2 * SET_STRIDE) / LINE_BYTES)
            else begin
                $fatal(1, "Conflict and isolated-miss stimulus addresses alias incorrectly");
            end
            for (int i = 0; i < MODEL_WORDS; i++) begin
                memory[i] = 32'h44332211 ^ (32'(i) << 16);
                expected[i] = memory[i];
            end
            accesses.request.probe_accept = 0;
            accesses.request.probe_address = RAM_BASE + (0);
            accesses.request.read_enable = 0;
            accesses.request.write_enable = 0;
            accesses.request.lock = 1'b0;
            accesses.request.halt = 0;
            accesses.request.clean = 0;
            accesses.request.size = ACCESS_WORD;
            accesses.request.address = RAM_BASE + (0);
            accesses.request.write_data = 0;
            repeat (2) begin
                @(negedge clk);
            end

            n_rst = 1;
            access(LINE_A, ACCESS_WORD, 0, 0, 1);
            // Every word, byte and halfword in both refill beats.
            for (int w = 0; w < 4; w++) begin
                for (int b = 0; b < 4; b++) begin
                    access(32'(LINE_A+4*w+b), ACCESS_BYTE, 1, 32'hdead80fe + 32'(b), 0);
                    access(32'(LINE_A+4*w+b), ACCESS_BYTE, 0, 0, 0);
                end
                for (int h = 0; h < 2; h++) begin
                    access(32'(LINE_A+4*w+2*h), ACCESS_HALF, 1, 32'hdeadbeef + 32'(h), 0);
                    access(32'(LINE_A+4*w+2*h), ACCESS_HALF, 0, 0, 0);
                end
                access(32'(LINE_A+4*w), ACCESS_WORD, 0, 0, 0);
            end
            consecutive_hits();
            synchronous_reads();
            access((LINE_A + SET_STRIDE + 3), ACCESS_BYTE, 1, 32'hffffff81, 1);
            access((LINE_A + 2 * SET_STRIDE + 14), ACCESS_HALF, 1, 32'hffffa0ff, 1);
            assert (writes == 2)
            else begin
                $fatal(1, "Dirty victim must write two beats");
            end

            access(LINE_A, ACCESS_WORD, 0, 0, 1);
            writeback_probe_collision();
            isolated_miss();
            stalled_probe_eviction();
            discarded_probe();
            // Populate both last-set ways after the probe trials, which use set 3 mod NUM_SETS.
            access((LINE_A + LAST_SET + 6), ACCESS_HALF, 1, 32'h12345678, 1);
            access((LAST_LINE + 15), ACCESS_BYTE, 1, 32'h123456ab, 1);
            resumable_clean();
            // A clean preserves resident data; a later store dirties it again.
            access((LAST_LINE + 15), ACCESS_BYTE, 1, 32'h000000cd, 0);
            resumable_clean();
            begin
                int before_writes;
                before_writes = writes;
                resumable_clean();
                assert (writes == before_writes)
                else begin
                    $fatal(1, "Empty clean wrote clean lines");
                end
            end
            // Halt still terminates after an earlier resumable maintenance scan.
            access((LAST_LINE + 15), ACCESS_BYTE, 1, 32'h000000ef, 0);
            @(negedge clk) accesses.request.halt = 1;
            wait (accesses.request.flushed);
            @(negedge clk);
            for (int i = 0; i < MODEL_WORDS; i++) begin
                assert (memory[i] == expected[i])
                else begin
                    $fatal(1, "Final RAM mismatch at %x", i*4);
                end
            end

            assert (reads % 2 == 0 && writes % 2 == 0)
            else begin
                $fatal(1, "Incomplete cache-line transfer");
            end

            assert (flush_captures > 0 && flush_writes == 2*flush_captures &&
                flushed_ways[NUM_SETS-1] == 2'b11 &&
                prefetched_writebacks > 0 && prepared_writebacks > 0)
            else begin
                $fatal(1, "Writeback preparation, flush capture or last-set coverage incomplete");
            end

            repeat (5) begin
                @(posedge clk);
            end

            assert (!accesses.bus.data_read && !accesses.bus.data_write)
            else begin
                $fatal(1, "Traffic after halt flush");
            end

            // Reset discards validity while physical bank data remains. The
            // first access after release must refill before exposing that data.
            #2;
            n_rst = 0;
            accesses.request.halt = 0;
            #1;
            assert (accesses.DUT.data_write_enable == '0 && !accesses.request.hit)
            else begin
                $fatal(1, "Reset left a bank write or CPU completion active");
            end
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1;
            access(LAST_LINE + 15, ACCESS_BYTE, 0, 0, 1);

            done = 1'b1;
        end
        // The case runs four maintenance scans.
        initial begin
            #(100000 + 4 * SCAN_NS);
            if (!done) begin
                $fatal(1, "D-cache test timeout");
            end
        end
