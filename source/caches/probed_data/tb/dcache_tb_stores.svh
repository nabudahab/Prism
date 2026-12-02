// A dcache at each queue depth receives overlapping stores, probes and failed refills. The
// memory model checks forwarding, drain ordering and visibility through maintenance.
// Trials 0..4 use queue depths 0, 1, 2, 4 and 8 respectively.
// Each trial runs 4000 seeded accesses with refill errors. Some of those accesses,
// and one across a demand refill fault, raise the next probe while the previous
// access is still enabled; the probe waits for its hit. Locked atomics check that
// line exclusion lasts from the lock grant until the locked write reaches the line.
// Run: make sim source/caches/probed_data/component.toml BENCH=dcache_tb

        localparam int DEPTH = depth_index == 0 ? 0 : 1 << (depth_index - 1);
        logic done = 1'b0;
        logic skipped = 1'b0;
        assign stores_done[depth_index] = done;
        assign stores_skipped[depth_index] = skipped;
        localparam word_t RAM = memory_map_pkg::RAM_BASE;
        localparam word_t IO = 32'h40000000;
        localparam int LINE_BYTES = 1 << (DBLK_W + DBYT_W);
        localparam int SET_STRIDE = NUM_SETS * LINE_BYTES;
        // Directed trials use the first 8 KiB. The same-set trials and the random
        // accesses stay below offset 5120 plus three set strides.
        localparam longint SPAN = 5120 + 3 * SET_STRIDE_BYTES > 8192 ? 5120 + 3 * SET_STRIDE_BYTES : 8192;
        localparam longint LIMIT = DEPTH > 0 ? INSTALLED_BYTES : CACHEABLE_BYTES; // bytes from RAM_BASE the span may reach
        localparam bit FITS = SPAN <= LIMIT;
        localparam int BYTES = FITS ? int'(SPAN) : 8192;
        // The random accesses cover 32 lines: four tags in each of the first eight
        // sets, or more tags in every set of a smaller cache.
        localparam int RANDOM_SETS = NUM_SETS < 8 ? NUM_SETS : 8;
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
        dcache #(.STORE_QUEUE_SIZE(DEPTH)) DUT(clk, n_rst, request, bus, coherent);
        `DCACHE_QUEUE_CHECK(DUT, request, DEPTH, clk, n_rst)
        byte unsigned memory[BYTES];
        byte unsigned golden[BYTES];
        byte unsigned device[64];
        byte unsigned device_golden[64];
        int unsigned rng = 32'h349abc71 ^ DEPTH;
        int age = 0;
        int delay_cycles = 0;
        bit pending = 0;
        word_t saved_address;
        beat_t saved_data;
        byte_mask_t saved_mask;
        bit saved_write;
        int beats = 0;
        int io_beats = 0;
        int io_expected = 0;
        int lost = 0;
        word_t lost_line;
        bit previous_failure = 0;
        bit inject = 0;
        word_t fail_address = 0;
        int pushes = 0;
        int pops = 0;
        int full_stalls = 0;
        int bypasses = 0;
        int overlapping_hits = 0;
        int forwards = 0;
        int partial_waits = 0;
        int priority_misses = 0;
        int dirty_drains = 0;
        int repair_probes = 0;
        int simultaneous_repairs = 0;
        int drain_probes = 0;
        int push_probes = 0;
        int clean_pending = 0;
        int halt_pending = 0;
        int operations = 0;
        int held_probes = 0; // Edges whose probe waits on an enabled access that does not hit.
        int fault_probes = 0; // Probes raised across a demand access that faults.
        // An outstanding access completes inside the next access, which raises
        // its probe while the outstanding one may still miss.
        bit outstanding = 0;
        word_t outstanding_address;
        access_size_t outstanding_size;
        bit outstanding_write;
        word_t outstanding_value;
        bit outstanding_fault;
        bit lock_granted_seen = 0; // lock_wait fell under the hart's current lock.
        bit locked_write_completed = 0; // The current lock's write completed with hit.
        int locked_writes = 0;
        int locked_write_stalls = 0; // Granted edges where the locked write waits without hit.
        int queued_locked_edges = 0; // Edges after completion while the locked store is still queued.
        wire active = stores[depth_index].bus.data_read || stores[depth_index].bus.data_write;
        wire in_ram = stores[depth_index].bus.data_address >= RAM && stores[depth_index].bus.data_address < RAM + BYTES;
        assign stores[depth_index].bus.data_wait = ZERO_WAIT ? !active : !pending || age < delay_cycles;
        assign stores[depth_index].bus.data_error = inject && stores[depth_index].bus.data_read && stores[depth_index].bus.data_address == fail_address;

        function automatic int unsigned random_word();
            rng ^= rng << 13;
            rng ^= rng >> 17;
            rng ^= rng << 5;
            return rng;
        endfunction

        function automatic int width_bytes(input access_size_t size);
            return size == ACCESS_BYTE ? 1 : size == ACCESS_HALF ? 2 : 4;
        endfunction

        // Places the 32 lines of a random offset below 512 across RANDOM_SETS sets, whole
        // set strides apart; with eight sets or fewer it returns RAM + offset.
        function automatic word_t random_address(input int offset);
            int line;
            line = offset / LINE_BYTES;
            return RAM + word_t'((line / RANDOM_SETS) * SET_STRIDE + (line % RANDOM_SETS) * LINE_BYTES + offset % LINE_BYTES);
        endfunction

        always_comb begin
            stores[depth_index].bus.data_read_data = '0;
            for (int b = 0; b < 8; b++) begin
                if (in_ram) begin
                    stores[depth_index].bus.data_read_data[8*b +: 8] = memory[int'(stores[depth_index].bus.data_address - RAM) + b];
                end
                else if (stores[depth_index].bus.data_address >= IO && stores[depth_index].bus.data_address < IO + 64) begin
                    stores[depth_index].bus.data_read_data[8*b +: 8] = device[int'(stores[depth_index].bus.data_address - IO) + b];
                end
            end
        end

        always @(posedge clk) begin
            if (n_rst && !done) begin
                if (active && (!pending || ZERO_WAIT)) begin
                    assert (stores[depth_index].bus.data_address[2:0] == 0 && !(stores[depth_index].bus.data_read && stores[depth_index].bus.data_write))
                    else begin
                        $fatal(1, "depth=%0d invalid fabric controls", DEPTH);
                    end
                    if (!in_ram) begin
                        assert (stores[depth_index].DUT.queue_empty && pushes == pops)
                        else begin
                            $fatal(1, "depth=%0d MMIO issued before older stores drained", DEPTH);
                        end
                        assert (stores[depth_index].bus.data_address == (stores[depth_index].request.address & 32'hfffffff8) &&
                            stores[depth_index].bus.data_write == stores[depth_index].request.write_enable && stores[depth_index].bus.data_read == stores[depth_index].request.read_enable &&
                            stores[depth_index].bus.data_mask == (byte_mask_t'((1 << width_bytes(stores[depth_index].request.size)) - 1) << stores[depth_index].request.address[2:0]) &&
                            (!stores[depth_index].bus.data_write || stores[depth_index].bus.data_write_data == (beat_t'(stores[depth_index].request.write_data) << (8 * stores[depth_index].request.address[2:0]))))
                        else begin
                            $fatal(1, "depth=%0d MMIO beat does not match the held hart request", DEPTH);
                        end
                    end
                end
                if (pending || (ZERO_WAIT && active)) begin
                    assert (ZERO_WAIT || (active && stores[depth_index].bus.data_address == saved_address && stores[depth_index].bus.data_write == saved_write &&
                        stores[depth_index].bus.data_mask == saved_mask && stores[depth_index].bus.data_write_data == saved_data))
                    else begin
                        $fatal(1, "depth=%0d changed held fabric beat", DEPTH);
                    end
                    if (!stores[depth_index].bus.data_wait) begin
                        beats++;
                        if (!in_ram) begin
                            assert (stores[depth_index].bus.data_address >= IO && stores[depth_index].bus.data_address < IO + 64 && stores[depth_index].DUT.queue_empty)
                            else begin
                                $fatal(1, "depth=%0d MMIO passed pending stores or invalid address", DEPTH);
                            end
                            io_beats++;
                            assert (io_beats == io_expected)
                            else begin
                                $fatal(1, "depth=%0d duplicate/out-of-order MMIO beat %0d expected %0d",
                                    DEPTH, io_beats, io_expected);
                            end
                        end
                        if (stores[depth_index].bus.data_write && !stores[depth_index].bus.data_error) begin
                            for (int b = 0; b < 8; b++) begin
                                if (stores[depth_index].bus.data_mask[b]) begin
                                    if (in_ram) begin
                                        memory[int'(stores[depth_index].bus.data_address - RAM) + b] <= stores[depth_index].bus.data_write_data[8*b +: 8];
                                    end
                                    else begin
                                        device[int'(stores[depth_index].bus.data_address - IO) + b] <= stores[depth_index].bus.data_write_data[8*b +: 8];
                                    end
                                end
                            end
                        end
                        pending <= 0;
                    end
                    else begin
                        age <= age + 1;
                    end
                end
                else if (active) begin
                    pending <= 1;
                    age <= 0;
                    delay_cycles <= (beats * 7 + DEPTH) % 9;
                    saved_address <= stores[depth_index].bus.data_address;
                    saved_data <= stores[depth_index].bus.data_write_data;
                    saved_mask <= stores[depth_index].bus.data_mask;
                    saved_write <= stores[depth_index].bus.data_write;
                end
                if (stores[depth_index].request.writeback_failed) begin
                    assert (!previous_failure && !stores[depth_index].request.access_fault)
                    else begin
                        $fatal(1, "depth=%0d deferred failure pulse or precise fault", DEPTH);
                    end
                    lost++;
                    lost_line = stores[depth_index].request.writeback_failed_line;
                end
                previous_failure = stores[depth_index].request.writeback_failed;
                // An unrelated demand miss takes the shared allocation path
                // before background work, even with older stores still queued.
                if (DEPTH > 0 && stores[depth_index].DUT.state == DCACHE_IDLE && stores[depth_index].request.read_enable &&
                        !stores[depth_index].DUT.uncached && !stores[depth_index].DUT.cache_error && !(|stores[depth_index].DUT.hit) && !stores[depth_index].DUT.queue_overlap &&
                        !stores[depth_index].request.clean && !stores[depth_index].request.halt) begin
                    assert (stores[depth_index].DUT.capture_miss && !stores[depth_index].DUT.capture_drain)
                    else begin
                        $fatal(1, "depth=%0d drain displaced a demand load miss", DEPTH);
                    end
                end
                pushes += int'(stores[depth_index].DUT.queue_push);
                pops += int'(stores[depth_index].DUT.queue_pop);
                full_stalls += int'(stores[depth_index].DUT.queue_full && stores[depth_index].request.write_enable && !stores[depth_index].request.hit);
                bypasses += int'((stores[depth_index].DUT.cache_access && stores[depth_index].request.write_enable) && !stores[depth_index].DUT.queue_empty);
                overlapping_hits += int'(stores[depth_index].request.write_enable && (|stores[depth_index].DUT.hit) && stores[depth_index].DUT.queue_overlap);
                if (DEPTH > 0 && stores[depth_index].request.write_enable && stores[depth_index].DUT.queue_overlap) begin
                    assert (!(stores[depth_index].DUT.cache_access && stores[depth_index].request.write_enable) && (!stores[depth_index].DUT.queue_full || !stores[depth_index].request.hit))
                    else begin
                        $fatal(1, "depth=%0d overlapping store bypassed the queue", DEPTH);
                    end
                end
                // Store completion never waits for the tag comparison: a full
                // queue holds every store, including a hit.
                if (DEPTH > 0 && stores[depth_index].request.write_enable && stores[depth_index].DUT.queue_full) begin
                    assert (!stores[depth_index].request.hit)
                    else begin
                        $fatal(1, "depth=%0d store completed with a full queue", DEPTH);
                    end
                end
                forwards += int'(stores[depth_index].request.hit && stores[depth_index].DUT.forward_load && DEPTH > 0);
                partial_waits += int'(stores[depth_index].request.read_enable && stores[depth_index].DUT.queue_overlap && !stores[depth_index].DUT.queue_covered && !stores[depth_index].request.hit);
                priority_misses += int'(stores[depth_index].DUT.capture_miss && !stores[depth_index].DUT.queue_empty);
                dirty_drains += int'(stores[depth_index].DUT.capture_drain &&
                    stores[depth_index].DUT.cache[stores[depth_index].DUT.head_addr.idx].frames[stores[depth_index].DUT.cache[stores[depth_index].DUT.head_addr.idx].lru].state == coherence_pkg::MODIFIED);
                drain_probes += int'(stores[depth_index].DUT.probe_taken && stores[depth_index].DUT.draining);
                push_probes += int'(stores[depth_index].DUT.probe_taken && stores[depth_index].DUT.queue_push);
                repair_probes += int'(stores[depth_index].DUT.probe_taken && stores[depth_index].DUT.draining && stores[depth_index].DUT.probe_addr.idx == stores[depth_index].DUT.miss_addr.idx);
                simultaneous_repairs += int'(stores[depth_index].DUT.probe_taken && stores[depth_index].DUT.drain_done && stores[depth_index].DUT.probe_addr.idx == stores[depth_index].DUT.miss_addr.idx);
                held_probes += int'(stores[depth_index].request.probe_accept && !stores[depth_index].request.hit &&
                    (stores[depth_index].request.read_enable || stores[depth_index].request.write_enable));
                assert (!stores[depth_index].DUT.probe_taken || stores[depth_index].request.hit ||
                    !(stores[depth_index].request.read_enable || stores[depth_index].request.write_enable))
                else begin
                    $fatal(1, "depth=%0d probe took effect while an enabled access did not hit", DEPTH);
                end
            end
        end

        // Waits for the enabled access to complete and checks its result.
        // Returns on the negedge before completion, leaving MEM stable.
        task automatic complete_access(
            input word_t address,
            input access_size_t size,
            input bit write_access,
            input word_t value,
            input bit fault
        );
            int cycles;
            word_t wanted;
            bit ram_access;
            ram_access = address >= RAM && address < RAM + BYTES;
            cycles = 0;
            do begin
                @(negedge clk);
                cycles++;
                assert (cycles < 3000)
                else begin
                    $fatal(1, "depth=%0d timeout address=%h state=%0d", DEPTH, address, stores[depth_index].DUT.state);
                end
            end
            while (!stores[depth_index].request.hit && !stores[depth_index].request.access_fault);
            assert (stores[depth_index].request.access_fault == fault && !(stores[depth_index].request.hit && stores[depth_index].request.access_fault))
            else begin
                $fatal(1, "depth=%0d address=%h fault=%b expected=%b", DEPTH, address, stores[depth_index].request.access_fault, fault);
            end
            wanted = 0;
            if (!fault) begin
                for (int b = 0; b < width_bytes(size); b++) begin
                    if (ram_access) begin
                        wanted[8*b +: 8] = golden[int'(address - RAM) + b];
                        if (write_access) begin
                            golden[int'(address - RAM) + b] = value[8*b +: 8];
                        end
                    end
                    else begin
                        wanted[8*b +: 8] = device_golden[int'(address - IO) + b];
                        if (write_access) begin
                            device_golden[int'(address - IO) + b] = value[8*b +: 8];
                        end
                    end
                end
                if (!write_access) begin
                    assert (stores[depth_index].request.read_data == wanted)
                    else begin
                        $fatal(1, "depth=%0d op=%0d address=%h size=%0d load=%h expected=%h",
                            DEPTH, operations, address, size, stores[depth_index].request.read_data, wanted);
                    end
                end
            end
            operations++;
        endtask

        // The next access captures its EX probe on the previous access's
        // completion edge, avoiding idle gaps that would drain the queue between
        // consecutive hart instructions. With leave_outstanding, the access
        // returns once enabled, and the next access raises its probe at once and
        // completes it, as a hart may (dcache_if.vh); the next operation must
        // then be access.
        task automatic access(
            input word_t address,
            input access_size_t size,
            input bit write_access,
            input word_t value = 0,
            input bit fault = 0,
            input bit leave_outstanding = 0
        );
            stores[depth_index].request.probe_address = address;
            stores[depth_index].request.probe_size = size;
            stores[depth_index].request.probe_accept = 1;
            if (outstanding) begin
                outstanding = 0;
                complete_access(outstanding_address, outstanding_size, outstanding_write, outstanding_value,
                    outstanding_fault);
                if (outstanding_fault) begin
                    // The faulting edge ignores the probe. Releasing the access
                    // lets the probe take effect on the next edge.
                    @(posedge clk);
                    #1;
                    stores[depth_index].request.read_enable = 0;
                    stores[depth_index].request.write_enable = 0;
                    fault_probes++;
                end
            end
            @(posedge clk);
            #1;
            stores[depth_index].request.probe_accept = 0;
            stores[depth_index].request.address = address;
            stores[depth_index].request.size = size;
            stores[depth_index].request.write_data = value;
            stores[depth_index].request.write_enable = write_access;
            stores[depth_index].request.read_enable = !write_access;
            if (!(address >= RAM && address < RAM + BYTES)) begin
                io_expected++;
            end
            if (leave_outstanding) begin
                outstanding = 1;
                outstanding_address = address;
                outstanding_size = size;
                outstanding_write = write_access;
                outstanding_value = value;
                outstanding_fault = fault;
            end
            else begin
                complete_access(address, size, write_access, value, fault);
            end
        endtask

        // Line lock (dcache_if.vh): once lock_wait falls, the cache keeps lock_wait
        // low and coherent.lock high until the locked write completes, including
        // while that write waits for a refill. After completion it keeps
        // coherent.lock high until lock_wait rises, and lock_wait rises only once
        // the write has left the store queue.
        always @(posedge clk) begin
            if (n_rst && !done) begin
                if (!stores[depth_index].request.lock) begin
                    lock_granted_seen = 0;
                    locked_write_completed = 0;
                end
                else begin
                    if (!stores[depth_index].request.lock_wait) begin
                        lock_granted_seen = 1;
                    end
                    if (lock_granted_seen && !locked_write_completed) begin
                        assert (stores[depth_index].coherent.lock && !stores[depth_index].request.lock_wait)
                        else begin
                            $fatal(1, "depth=%0d released line exclusion before the locked write completed lock=%b lock_wait=%b",
                                DEPTH, stores[depth_index].coherent.lock, stores[depth_index].request.lock_wait);
                        end
                        locked_write_stalls += int'(stores[depth_index].request.write_enable && !stores[depth_index].request.hit);
                        locked_write_completed = stores[depth_index].request.write_enable && stores[depth_index].request.hit;
                        locked_writes += int'(locked_write_completed);
                    end
                    else if (locked_write_completed && !stores[depth_index].request.lock_wait) begin
                        assert (stores[depth_index].coherent.lock)
                        else begin
                            $fatal(1, "depth=%0d released line exclusion before the locked write reached the line", DEPTH);
                        end
                        queued_locked_edges++;
                    end
                    else if (locked_write_completed) begin
                        assert (stores[depth_index].DUT.queue_empty)
                        else begin
                            $fatal(1, "depth=%0d lock_wait rose while the locked store was still queued", DEPTH);
                        end
                    end
                end
            end
        end

        // Runs an atomic as a hart does: raise lock with the address, enable
        // accesses once lock_wait falls, then hold lock after the write until
        // lock_wait rises. read_first gives an AMO; without it, an SC.
        task automatic locked_atomic(input word_t address, input bit read_first, input word_t value);
            int cycles;
            idle();
            stores[depth_index].request.address = address;
            stores[depth_index].request.lock = 1'b1;
            cycles = 0;
            do begin
                @(negedge clk);
                cycles++;
                assert (cycles < 1000)
                else begin
                    $fatal(1, "depth=%0d lock at %h never granted", DEPTH, address);
                end
            end
            while (stores[depth_index].request.lock_wait);
            if (read_first) begin
                access(address, ACCESS_WORD, 0);
            end
            access(address, ACCESS_WORD, 1, value);
            idle();
            cycles = 0;
            while (!stores[depth_index].request.lock_wait) begin
                @(negedge clk);
                cycles++;
                assert (cycles < 1000)
                else begin
                    $fatal(1, "depth=%0d locked write at %h never reached the line", DEPTH, address);
                end
            end
            stores[depth_index].request.lock = 1'b0;
            @(negedge clk);
        endtask

        task automatic idle(input int cycles = 0);
            @(posedge clk);
            #1;
            stores[depth_index].request.read_enable = 0;
            stores[depth_index].request.write_enable = 0;
            repeat (cycles + 1) begin
                @(negedge clk);
            end
        endtask

        task automatic check_memory;
            for (int i = 0; i < BYTES; i++) begin
                assert (memory[i] == golden[i])
                else begin
                    $fatal(1, "depth=%0d memory byte %h got %h expected %h", DEPTH, RAM + 32'(i), memory[i], golden[i]);
                end
            end
            for (int i = 0; i < 64; i++) begin
                assert (device[i] == device_golden[i])
                else begin
                    $fatal(1, "depth=%0d MMIO byte %0d mismatch", DEPTH, i);
                end
            end
            assert (io_beats == io_expected && pushes == pops)
            else begin
                $fatal(1, "depth=%0d outstanding stores/device accesses", DEPTH);
            end
        endtask

        task automatic maintenance(input bit terminal = 0);
            int cycles;
            idle();
            stores[depth_index].request.clean = !terminal;
            stores[depth_index].request.halt = terminal;
            clean_pending += int'(!terminal && !stores[depth_index].DUT.queue_empty);
            halt_pending += int'(terminal && !stores[depth_index].DUT.queue_empty);
            cycles = 0;
            do begin
                @(negedge clk);
                cycles++;
                assert (cycles < 5000 + SCAN_EDGES && !stores[depth_index].request.access_fault)
                else begin
                    $fatal(1, "depth=%0d maintenance timeout/fault", DEPTH);
                end
            end
            while (!(terminal ? stores[depth_index].request.flushed : stores[depth_index].request.clean_done));
            check_memory();
            repeat (3) begin
                @(negedge clk);
                assert (!active && (terminal ? stores[depth_index].request.flushed : stores[depth_index].request.clean_done))
                else begin
                    $fatal(1, "depth=%0d repeated maintenance", DEPTH);
                end
            end
            if (!terminal) begin
                stores[depth_index].request.clean = 0;
                @(negedge clk);
            end
        endtask

        // Dummy probes represent EX probes whose accesses never enable, such
        // as squashed loads, while a queued dirty eviction prepares. They read
        // the head's own set row, so the drain can still capture its line, but
        // they deny the victim's upper-row read. The cache must wait in
        // WB_READ without a bus request, then write both beats back to back
        // once the port is free.
        task automatic preempt_writeback_reads;
            word_t first;
            word_t second;
            word_t third;
            int cycles;
            first = RAM + 5120; // first, second and third share one set.
            second = first + SET_STRIDE;
            third = second + SET_STRIDE;
            maintenance();
            access(first, ACCESS_WORD, 1, 32'h12345678);
            idle(100);
            access(second, ACCESS_WORD, 1, 32'habcdef01);
            idle(100);
            access(third, ACCESS_WORD, 1, 32'h76543210);
            // The store completes on the next edge, which also accepts the first probe.
            stores[depth_index].request.probe_address = first;
            stores[depth_index].request.probe_size = ACCESS_WORD;
            stores[depth_index].request.probe_accept = 1;
            idle();
            cycles = 0;
            while (stores[depth_index].DUT.state != DCACHE_WB_READ) begin
                @(negedge clk);
                cycles++;
                assert (cycles < 100)
                else begin
                    $fatal(1, "depth=%0d did not start the directed dirty eviction", DEPTH);
                end
            end
            repeat (4) begin
                @(posedge clk);
                #1;
                assert (stores[depth_index].DUT.state == DCACHE_WB_READ && !active)
                else begin
                    $fatal(1, "depth=%0d started a write-back while the read port was occupied", DEPTH);
                end
            end
            @(negedge clk);
            stores[depth_index].request.probe_accept = 0;
            cycles = 0;
            // One edge reads the upper beat; the next launches the low beat.
            do begin
                @(posedge clk);
                #1;
                cycles++;
                assert (cycles <= 2)
                else begin
                    $fatal(1, "depth=%0d did not resume after releasing the read port", DEPTH);
                end
            end
            while (stores[depth_index].DUT.state != DCACHE_WB_LOW);
            assert (stores[depth_index].bus.data_write && !stores[depth_index].bus.data_address[3])
            else begin
                $fatal(1, "depth=%0d started with the wrong writeback beat", DEPTH);
            end
            while (stores[depth_index].bus.data_wait) begin
                @(negedge clk);
            end
            @(posedge clk);
            #1;
            assert (stores[depth_index].DUT.state == DCACHE_WB_HIGH && stores[depth_index].bus.data_write &&
                stores[depth_index].bus.data_address[3])
            else begin
                $fatal(1, "depth=%0d left a gap between writeback beats", DEPTH);
            end
            cycles = 0;
            while (!stores[depth_index].DUT.queue_empty || stores[depth_index].DUT.state != DCACHE_IDLE) begin
                @(negedge clk);
                cycles++;
                assert (cycles < 100)
                else begin
                    $fatal(1, "depth=%0d directed dirty eviction did not drain", DEPTH);
                end
            end
            maintenance();
        endtask

        initial begin : run_stores
            int before_count;
            int reported;
            int offset;
            int size_code;
            access_size_t size;
            word_t address;
            word_t failed_original;
            if (!FITS) begin
                $display("SKIP: stores DEPTH=%0d: %0d sets need %0d bytes of %s; it holds %0d",
                    DEPTH, NUM_SETS, SPAN, limit_name(DEPTH > 0), LIMIT);
                skipped = 1;
                done = 1;
                disable run_stores;
            end
            for (int i = 0; i < BYTES; i++) begin
                memory[i] = 8'((i * 37) ^ (i >> 3));
                golden[i] = memory[i];
            end
            for (int i = 0; i < 64; i++) begin
                device[i] = 8'(i ^ 8'h59);
                device_golden[i] = device[i];
            end
            stores[depth_index].request.probe_accept = 0;
            stores[depth_index].request.probe_address = RAM;
            stores[depth_index].request.probe_size = ACCESS_WORD;
            stores[depth_index].request.read_enable = 0;
            stores[depth_index].request.write_enable = 0;
            stores[depth_index].request.lock = 1'b0;
            stores[depth_index].request.halt = 0;
            stores[depth_index].request.clean = 0;
            stores[depth_index].request.size = ACCESS_WORD;
            stores[depth_index].request.address = RAM;
            stores[depth_index].request.write_data = 0;
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1;

            // A resident store passes unrelated queued misses; a full queue must
            // instead stall another miss until the oldest entry has drained.
            access(RAM, ACCESS_WORD, 0);
            for (int i = 0; i < DEPTH; i++) begin
                access(RAM + 1024 + 32'(16*i), ACCESS_WORD, 1, 32'h87230100 + 32'(i));
            end
            access(RAM, ACCESS_BYTE, 1, 32'h43);
            access(RAM + 2048, ACCESS_WORD, 1, 32'h778899aa);
            access(RAM + 2048, ACCESS_WORD, 0);
            maintenance();

            // A demand refill of an unmodified word in the queued store's line
            // makes that line resident before the queue drains. A younger store
            // to the queued bytes must remain behind it even though its tags hit.
            access(RAM + 3072, ACCESS_WORD, 1, 32'h10203040);
            access(RAM + 3076, ACCESS_WORD, 0);
            access(RAM + 3073, ACCESS_BYTE, 1, 32'hf1);
            access(RAM + 3072, ACCESS_WORD, 0);
            maintenance();

            // A lone queued byte covers a byte load but cannot cover a word.
            // This remains a partial-cover case even with only one queue slot.
            access(RAM + 3585, ACCESS_BYTE, 1, 32'h83);
            access(RAM + 3585, ACCESS_BYTE, 0);
            access(RAM + 3584, ACCESS_WORD, 0);
            maintenance();

            // Covered loads exercise every naturally aligned lane and size in
            // both beats. A byte store followed by a word load requires draining.
            for (int w = 0; w < 8; w++) begin
                address = RAM + 4096 + 32'(128*w + 4*(w % 4));
                access(address, ACCESS_WORD, 1, 32'hfedcba98 ^ 32'(w));
                for (int b = 0; b < 4; b++) begin
                    access(address + 32'(b), ACCESS_BYTE, 0);
                end
                for (int h = 0; h < 2; h++) begin
                    access(address + 32'(2*h), ACCESS_HALF, 0);
                end
                access(address, ACCESS_WORD, 0);
                access(address + 3, ACCESS_BYTE, 1, 32'h61);
                access(address, ACCESS_WORD, 0);
            end
            maintenance();

            // Dirty same-set victims force a drain through writeback, then a
            // probe accepted during the refill must survive replacement repair.
            access(RAM + 64, ACCESS_WORD, 1, 32'h11112222);
            access(RAM + 64 + SET_STRIDE, ACCESS_WORD, 1, 32'h33334444);
            idle(100);
            access(RAM + 64 + 2 * SET_STRIDE, ACCESS_WORD, 1, 32'h55556666);
            idle(2);
            if (DEPTH > 0) begin
                while (stores[depth_index].DUT.state != DCACHE_FILL_LOW) begin
                    @(negedge clk);
                end
            end
            access(RAM + 64, ACCESS_WORD, 0);
            access(RAM + 64 + 2 * SET_STRIDE, ACCESS_WORD, 0);
            maintenance();

            // Capture a probe for the installed line on the drain's last
            // refill edge; repair must use this probe rather than the old MEM address.
            if (DEPTH > 0) begin
                access(RAM + 5888, ACCESS_WORD, 1, 32'h76543210);
                idle(2);
                while (!(stores[depth_index].DUT.state == DCACHE_FILL_HIGH && !stores[depth_index].bus.data_wait)) begin
                    @(negedge clk);
                end
                access(RAM + 5888, ACCESS_WORD, 0);
                maintenance();
            end

            for (int b = 0; b < 8; b++) begin
                access(RAM + 5504 + 32'(16*b), ACCESS_WORD, 1, 32'hfeed0010 + 32'(b));
                access(IO + 32'(b), ACCESS_BYTE, 1, 32'ha0 + 32'(b));
                access(IO + 32'(b), ACCESS_BYTE, 0);
            end
            access(IO + 10, ACCESS_HALF, 1, 32'hcdef);
            access(IO + 10, ACCESS_HALF, 0);
            access(IO + 12, ACCESS_WORD, 1, 32'hfedcba98);
            access(IO + 12, ACCESS_WORD, 0);
            maintenance();

            // Errors on either refill beat discard a queued store but never
            // fault an unrelated held load. Without a queue the store faults.
            for (int high = 0; high < 2; high++) begin
                address = RAM + 6144 + 32'(128*high);
                inject = 1;
                fail_address = address + 32'(8*high);
                reported = lost;
                for (int b = 0; b < 4; b++) begin
                    failed_original[8*b +: 8] = golden[int'(address - RAM) + b];
                end
                access(address, ACCESS_WORD, 1, 32'hdeadbeef, DEPTH == 0);
                if (DEPTH > 0) begin
                    idle(2);
                    access(address + 16, ACCESS_WORD, 0);
                    idle(80);
                    assert (lost == reported + 1 && lost_line == address && stores[depth_index].DUT.queue_empty)
                    else begin
                        $fatal(1, "depth=%0d drain error count/line/pop", DEPTH);
                    end
                    for (int b = 0; b < 4; b++) begin
                        golden[int'(address - RAM) + b] = failed_original[8*b +: 8];
                    end
                end
                else begin
                    idle();
                    assert (lost == reported)
                    else begin
                        $fatal(1, "Unqueued store reported deferred failure");
                    end
                end
                inject = 0;
                access(address, ACCESS_WORD, 0);
            end
            maintenance();
            for (int high = 0; high < 2; high++) begin
                address = RAM + 6656 + 32'(128*high);
                inject = 1;
                fail_address = address + 32'(8*high);
                reported = lost;
                access(address, ACCESS_WORD, 0, 0, 1);
                idle();
                assert (lost == reported)
                else begin
                    $fatal(1, "depth=%0d demand fault reported as deferred failure", DEPTH);
                end
                inject = 0;
                access(address, ACCESS_WORD, 0);
            end

            // A probe raised while a demand load misses waits for that load. A
            // refill fault completes the load without the probe, which then
            // prepares the next access on an edge with no access enabled.
            address = RAM + 6912;
            inject = 1;
            fail_address = address;
            reported = lost;
            access(address, ACCESS_WORD, 0, 0, 1, 1);
            access(RAM + 7168, ACCESS_WORD, 0);
            inject = 0;
            assert (lost == reported && fault_probes == 1)
            else begin
                $fatal(1, "depth=%0d probe across a demand fault: lost=%0d fault_probes=%0d", DEPTH, lost - reported,
                    fault_probes);
            end

            if (DEPTH > 0) begin
                preempt_writeback_reads();
            end

            // The SC misses: without a queue its write waits for the refill under
            // the lock; with a queue it completes into the queue and the lock lasts
            // through the drain. The AMO's read refills, then its write hits.
            locked_atomic(RAM + 7424, 0, 32'h5c0ffee5);
            locked_atomic(RAM + 7936, 1, 32'ha70a70a7);
            assert (locked_writes == 2 && (DEPTH > 0 || locked_write_stalls > 0) &&
                (DEPTH == 0 || queued_locked_edges > 0))
            else begin
                $fatal(1, "depth=%0d locked coverage writes=%0d stalls=%0d queued=%0d", DEPTH, locked_writes,
                    locked_write_stalls, queued_locked_edges);
            end

            // Four or more tags per set exceed associativity; frequent subword writes
            // and bursty issue retain queue pressure while occasional gaps drain.
            for (int i = 0; i < 4000; i++) begin
                size_code = int'(random_word() % 3);
                size = access_size_t'(size_code);
                offset = int'(random_word() % 512);
                offset &= ~(width_bytes(size) - 1);
                // An outstanding access needs another access next.
                access(random_address(offset), size, random_word() % 5 < 3, random_word(), 0,
                    i % 97 != 0 && i % 31 != 0 && i < 3999 && random_word() % 4 == 0);
                if (i % 97 == 0) begin
                    maintenance();
                end
                else if (i % 31 == 0) begin
                    idle(int'(random_word() % 8));
                end
            end
            maintenance();
            before_count = pushes;
            access(RAM + 7680, ACCESS_WORD, 1, 32'h56473829);
            maintenance(1);
            // A store hit passes queued stores only while the queue has
            // space, which a one-entry queue never has while nonempty.
            if (DEPTH > 0) begin
                assert (pushes > before_count && full_stalls > 0 && (bypasses > 0 || DEPTH == 1) &&
                    overlapping_hits > 0 && forwards > 0 && partial_waits > 0 &&
                    priority_misses > 0 && dirty_drains > 0 && repair_probes > 0 &&
                    simultaneous_repairs > 0 && drain_probes > 0 && push_probes > 0 && clean_pending > 0 && halt_pending > 0)
                else begin
                    $fatal(1, "depth=%0d missing coverage full=%0d bypass=%0d overlap=%0d forward=%0d partial=%0d demand=%0d dirty=%0d repair=%0d",
                        DEPTH, full_stalls, bypasses, overlapping_hits, forwards, partial_waits, priority_misses, dirty_drains, repair_probes);
                end
            end
            $display("CASE stores DEPTH=%0d operations=%0d beats=%0d pushes=%0d full=%0d bypass=%0d overlap=%0d forward=%0d partial=%0d demand=%0d dirty=%0d repair=%0d",
                DEPTH, operations, beats, pushes, full_stalls, bypasses, overlapping_hits,
                forwards, partial_waits, priority_misses, dirty_drains, repair_probes);
            assert (held_probes > 0)
            else begin
                $fatal(1, "depth=%0d no probe waited on an access that missed", DEPTH);
            end
            $display("PROBES DEPTH=%0d during_drain=%0d push_on_capture=%0d held=%0d", DEPTH, drain_probes, push_probes,
                held_probes);
            done = 1;
        end
