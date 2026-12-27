// Two caches share a fabric with a masked bus master and a delayed tile clock.
// Each trial checks every word of a dirty peer refill, queued or direct
// stores, an ownership upgrade, a master's dirty-line drain, line locks and
// reservation invalidation, same-set dirty eviction and maintenance
// write-back. The trial's expected addresses use the selected geometry.
// Run: make sim source/caches/probed_data/component.toml BENCH=dcache_tb
// Run: make sim source/caches/nonblocking_data/component.toml BENCH=nonblocking_data_tb
    for (genvar trial = 0; trial < 2; trial++) begin : trials
        import atomic_snoop_uarch_pkg::*;
        import coherence_pkg::*;

        // Trial 0 reads clean lines from memory. Trial 1 takes them from a peer.
        localparam int WORDS = DLINE_BYTES / 4;
        localparam int LAST_WORD = DLINE_BYTES - 4;
        localparam longint CAPACITY_SPAN = DWAYS * SET_STRIDE_BYTES + 2 * DLINE_BYTES;
        localparam word_t BASE = memory_map_pkg::RAM_BASE;
        localparam word_t EVICT_BASE = BASE + word_t'(DLINE_BYTES);
        localparam word_t PEER_VALUE = 32'hca5e_4567;
        localparam word_t UPGRADE_VALUE = 32'hb00c_1234;
        localparam longint LIMIT = 100_000 + 20 * SCAN_NS;

        logic clk = 0;
        logic tile_clk = 0;
        logic n_rst = 0;
        logic done = 0;
        logic reserve = 0;
        logic reservation_valid;
        always #5 clk = !clk;
        always #17 tile_clk = !tile_clk;

        dcache_if owner();
        dcache_if peer();
        cache_fabric_if port[2]();
        coherent_bus_if sideband[2]();
        cache_fabric_if peer_port();
        coherent_bus_if peer_sideband();
        memory_port_if ram();
        mmio_if master[1]();
        assign master[0].clk = clk;
        assign master[0].n_rst = n_rst;

        `PRISM_GEOMETRY_CACHE owner_cache(clk, n_rst, owner, port[0], sideband[0]);
        `PRISM_GEOMETRY_CACHE peer_cache(tile_clk, n_rst, peer, peer_port, peer_sideband);
        tile_fabric_cdc bridge(clk, n_rst, 1'b0, tile_clk, n_rst, peer_port, peer_sideband, port[1], sideband[1]);
        atomic_snoop_bus #(.NUM_TILES(2), .NUM_MASTERS(1), .REGISTERED_REQUEST(trial == 1),
            .REGISTERED_RESPONSE(trial == 0), .CLEAN_LINE_SOURCE(trial == 0 ? FROM_MEMORY : FROM_PEER))
            fabric(clk, n_rst, port, sideband, master, ram);
        reservation_set #(.RESERVATION_BYTES(4), .INVALIDATE_BYTES(LINE_BYTES)) reservation (
            .clk(clk),
            .n_rst(n_rst),
            .reserve(reserve),
            .clear(1'b0),
            .invalidate(owner.snooped),
            .invalidate_address(owner.snooped_address),
            .address(BASE),
            .match(reservation_valid)
        );

        function automatic word_t initial_word(input word_t address);
            return address ^ 32'h7654_3210;
        endfunction

        beat_t stored[word_t];
        int reads = 0;
        int writes = 0;
        word_t fail_address = '0;
        bit reject_reads = 0;
        assign ram.complete = ram.valid;
        assign ram.error = ram.valid && reject_reads && ram.operation == MEMORY_READ && ram.address == fail_address;

        // The write count advances after storage updates, including writes to the held address.
        always @(ram.address or writes) begin
            ram.read_data = stored.exists(ram.address) != 0 ? stored[ram.address] :
                {initial_word(ram.address + 4), initial_word(ram.address)};
        end

        always @(posedge clk) begin
            if (n_rst && ram.valid) begin
                if (ram.operation == MEMORY_WRITE) begin
                    stored[ram.address] = ram.write_data;
                    writes++;
                end
                else begin
                    reads++;
                end
            end
        end

        // Only one tile issues a hart request at a time. Drive whole vectors
        // so Verilator 5.020 reevaluates the cache inputs after each timed task update.
        logic access_write = 0;
        logic [1:0] clean = '0;
        logic [1:0] lock = '0;
        logic [1:0] probe = '0;
        logic [1:0] active = '0;
        logic [1:0] hit;
        logic [1:0] fault;
        logic [1:0] locked;
        logic [1:0] clean_done;
        word_t request_address = '0;
        word_t request_data = '0;
        word_t results[2];

        assign owner.probe_accept = probe[0];
        assign owner.probe_address = request_address;
        assign owner.probe_size = ACCESS_WORD;
        assign owner.read_enable = active[0] && !access_write;
        assign owner.write_enable = active[0] && access_write;
        assign owner.address = request_address;
        assign owner.write_data = request_data;
        assign owner.size = ACCESS_WORD;
        assign owner.clean = clean[0];
        assign owner.halt = 1'b0;
        assign owner.lock = lock[0];
        assign owner.defer_ready = 1'b0;
        assign owner.access_id = 1'b0;
        assign owner.next_enable = 1'b0;
        assign owner.next_write = 1'b0;
        assign owner.next_address = '0;
        assign owner.next_size = ACCESS_WORD;
        assign owner.next_write_data = '0;
        assign hit[0] = owner.hit;
        assign fault[0] = owner.access_fault;
        assign locked[0] = !owner.lock_wait;
        assign clean_done[0] = owner.clean_done;
        assign results[0] = owner.read_data;

        assign peer.probe_accept = probe[1];
        assign peer.probe_address = request_address;
        assign peer.probe_size = ACCESS_WORD;
        assign peer.read_enable = active[1] && !access_write;
        assign peer.write_enable = active[1] && access_write;
        assign peer.address = request_address;
        assign peer.write_data = request_data;
        assign peer.size = ACCESS_WORD;
        assign peer.clean = clean[1];
        assign peer.halt = 1'b0;
        assign peer.lock = lock[1];
        assign peer.defer_ready = 1'b0;
        assign peer.access_id = 1'b0;
        assign peer.next_enable = 1'b0;
        assign peer.next_write = 1'b0;
        assign peer.next_address = '0;
        assign peer.next_size = ACCESS_WORD;
        assign peer.next_write_data = '0;
        assign hit[1] = peer.hit;
        assign fault[1] = peer.access_fault;
        assign locked[1] = !peer.lock_wait;
        assign clean_done[1] = peer.clean_done;
        assign results[1] = peer.read_data;

        task automatic falling(input int tile);
            if (tile == 0) begin
                @(negedge clk);
            end
            else begin
                @(negedge tile_clk);
            end
        endtask

        task automatic rising(input int tile);
            if (tile == 0) begin
                @(posedge clk);
            end
            else begin
                @(posedge tile_clk);
            end
        endtask

        task automatic access(input int tile, input word_t address, input bit write_word,
            input word_t value, input bit expect_fault = 0);
            falling(tile);
            request_address = address;
            request_data = value;
            access_write = write_word;
            probe = 2'b01 << tile;
            falling(tile);
            probe = '0;
            active = 2'b01 << tile;
            do begin
                rising(tile);
            end while (!(hit[tile] || fault[tile]));
            assert (fault[tile] == expect_fault && (expect_fault || write_word || results[tile] == value))
            else begin
                $fatal(1, "Geometry trial %0d tile %0d address %h hit=%b fault=%b data=%h expected=%h",
                    trial, tile, address, hit[tile], fault[tile], results[tile], value);
            end
            falling(tile);
            active = '0;
        endtask

        // The cache requests its line lock only after its queue has drained.
        task automatic drain_stores(input int tile);
            falling(tile);
            lock = 2'b01 << tile;
            do begin
                rising(tile);
            end while (!locked[tile]);
            falling(tile);
            lock = '0;
            repeat (5) begin
                falling(tile);
            end
        endtask

        initial begin
            int read_start;
            int write_start;
            word_t address;
            master[0].valid = 0;
            master[0].write = 0;
            master[0].address = BASE + word_t'(DLINE_BYTES - BEAT_BYTES);
            master[0].write_data = '0;
            master[0].byte_enable = 8'hf0;
            repeat (3) begin
                @(negedge tile_clk);
            end
            n_rst = 1;

            access(0, BASE + word_t'(LAST_WORD), 1, PEER_VALUE);
            access(0, BASE + word_t'(LAST_WORD), 0, PEER_VALUE);
            drain_stores(0);
            read_start = reads;
            write_start = writes;
            // With a MODIFIED peer, each word comes from the peer and reaches RAM.
            for (int word_index = WORDS - 1; word_index >= 0; word_index--) begin
                address = BASE + word_t'(4 * word_index);
                access(1, address, 0, word_index == WORDS - 1 ? PEER_VALUE : initial_word(address));
            end
            assert (reads == read_start && writes == write_start + LINE_BEATS)
            else begin
                $fatal(1, "Dirty peer refill used %0d reads and %0d writes", reads - read_start, writes - write_start);
            end

            access(1, BASE + word_t'(LAST_WORD), 1, UPGRADE_VALUE);
            drain_stores(1);
            read_start = reads;
            write_start = writes;
            @(negedge clk);
            request_address = BASE;
            lock = 2'b01;
            reserve = 1;
            @(negedge clk);
            reserve = 0;
            wait (locked[0]);
            @(negedge clk);
            master[0].valid = 1;
            // A lock on the first word also protects a master beat at the end of the line.
            repeat (5) begin
                @(negedge clk);
                assert (!master[0].ready && reservation_valid && writes == write_start)
                else begin
                    $fatal(1, "A master entered a locked line");
                end
            end
            lock = '0;
            do begin
                @(posedge clk);
            end while (!master[0].ready);
            assert (!master[0].error && master[0].read_data[63:32] == UPGRADE_VALUE &&
                writes == write_start + LINE_BEATS)
            else begin
                $fatal(1, "Masked read did not follow the dirty line to memory");
            end
            @(negedge clk);
            master[0].valid = 0;
            assert (reads == read_start + 1 && !reservation_valid)
            else begin
                $fatal(1, "Masked read did not complete once and clear the line's reservation");
            end
            read_start = reads;
            access(0, BASE + word_t'(LAST_WORD), 0, UPGRADE_VALUE);
            assert (reads == read_start + (trial == 0 ? LINE_BEATS : 0))
            else begin
                $fatal(1, "Clean-line refill used the wrong source");
            end

            if (CAPACITY_SPAN <= INSTALLED_BYTES) begin
                write_start = writes;
                for (int way = 0; way <= DWAYS; way++) begin
                    address = EVICT_BASE + word_t'(way * SET_STRIDE_BYTES) + word_t'(LAST_WORD);
                    access(1, address, 1, PEER_VALUE + word_t'(way));
                    drain_stores(1);
                end
                assert (writes == write_start + LINE_BEATS)
                else begin
                    $fatal(1, "Equal-set allocation did not write one victim line");
                end

                falling(1);
                clean = 2'b10;
                wait (clean_done[1]);
                falling(1);
                clean = '0;
                assert (writes == write_start + (DWAYS + 1) * LINE_BEATS)
                else begin
                    $fatal(1, "Clean did not write every dirty line in the full set");
                end
                for (int way = 0; way <= DWAYS; way++) begin
                    address = EVICT_BASE + word_t'(way * SET_STRIDE_BYTES) + word_t'(LAST_WORD);
                    access(0, address, 0, PEER_VALUE + word_t'(way));
                end
            end
            else begin
                $display("SKIP: geometry eviction span %0d exceeds installed RAM", CAPACITY_SPAN);
            end

            // A failed final beat must leave the partially refilled line invalid.
            address = BASE + word_t'(2 * DLINE_BYTES);
            fail_address = address + word_t'(DLINE_BYTES - BEAT_BYTES);
            reject_reads = 1;
            access(1, address, 0, 0, 1);
            reject_reads = 0;
            access(1, address, 0, initial_word(address));

            $display("PASS: dcache geometry: %0d sets, %0d ways, %0d-byte lines, trial %0d",
                NUM_SETS, DWAYS, DLINE_BYTES, trial);
            done = 1;
        end

        initial begin
            #(LIMIT);
            assert (done)
            else begin
                $fatal(1, "Timeout in geometry trial %0d", trial);
            end
        end
        assign geometry_done[trial] = done;
    end
