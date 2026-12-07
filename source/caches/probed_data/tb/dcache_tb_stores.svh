// A dcache at each queue depth receives overlapping stores, probes and failed refills. The
// memory model checks forwarding, drain ordering and visibility through maintenance.
// Trials 0..4 use queue depths 0, 1, 2, 4 and 8 respectively.
// Each trial runs 4000 seeded accesses with refill errors. Some of those accesses,
// and one across a demand refill fault, raise the next probe while the previous
// access is still enabled; the probe waits for its hit. Locked atomics check that
// line exclusion lasts from the lock grant until the locked write reaches the line.
// Run: make sim source/caches/probed_data/component.toml BENCH=dcache_tb

        int depth_index = 0;
        int depth;
        longint limit;
        time trial_start;
        bit [STORE_TRIALS-1:0] finished;
        wire running = !finished[depth_index];
        bit [STORE_TRIALS-1:0] skipped;
        assign stores_done = finished;
        assign stores_skipped = skipped;
        localparam word_t RAM = memory_map_pkg::RAM_BASE;
        localparam word_t IO = 32'h40000000;
        localparam int LINE_BYTES = 1 << (DBLK_W + DBYT_W);
        localparam int SET_STRIDE = NUM_SETS * LINE_BYTES;
        // Directed trials use the first 8 KiB. The same-set trials and the random
        // accesses stay below offset 5120 plus three set strides.
        localparam longint SPAN = 5120 + 3 * SET_STRIDE_BYTES > 8192 ? 5120 + 3 * SET_STRIDE_BYTES : 8192;
        // The memory model needs only the largest span of a trial that fits.
        localparam int BYTES = SPAN <= CACHEABLE_BYTES || SPAN <= INSTALLED_BYTES ? int'(SPAN) : 8192;
        // The random accesses cover 32 lines: four tags in each of the first eight
        // sets, or more tags in every set of a smaller cache.
        localparam int RANDOM_SETS = NUM_SETS < 8 ? NUM_SETS : 8;
        logic clk = 0;
        logic n_rst = 0;
        always #5 begin
            clk = !clk;
        end
        dcache_if request();
        cache_fabric_if bus();
        coherent_bus_if coherent();
        typedef struct packed {
            logic cache_access;
            logic cache_error;
            logic capture_drain;
            logic capture_miss;
            logic drain_done;
            logic draining;
            logic forward_load;
            logic [1:0] hit;
            logic probe_taken;
            logic queue_covered;
            logic queue_empty;
            logic queue_full;
            logic queue_overlap;
            logic queue_pop;
            logic queue_push;
            dcache_state_t state;
            logic uncached;
            logic head_victim_modified;
            logic probe_matches_miss;
        } dut_observation_t;
        wire dut_observation_t observations[STORE_TRIALS];
        wire dut_observation_t dut = observations[depth_index];
        wire request_hit[STORE_TRIALS];
        assign stores.request.hit = request_hit[depth_index];
        wire request_access_fault[STORE_TRIALS];
        assign stores.request.access_fault = request_access_fault[depth_index];
        wire word_t request_read_data[STORE_TRIALS];
        assign stores.request.read_data = request_read_data[depth_index];
        wire request_clean_done[STORE_TRIALS];
        assign stores.request.clean_done = request_clean_done[depth_index];
        wire request_flushed[STORE_TRIALS];
        assign stores.request.flushed = request_flushed[depth_index];
        wire request_lock_wait[STORE_TRIALS];
        assign stores.request.lock_wait = request_lock_wait[depth_index];
        wire request_writeback_failed[STORE_TRIALS];
        assign stores.request.writeback_failed = request_writeback_failed[depth_index];
        wire word_t request_writeback_failed_line[STORE_TRIALS];
        assign stores.request.writeback_failed_line = request_writeback_failed_line[depth_index];
        wire bus_data_read[STORE_TRIALS];
        assign stores.bus.data_read = bus_data_read[depth_index];
        wire bus_data_write[STORE_TRIALS];
        assign stores.bus.data_write = bus_data_write[depth_index];
        wire word_t bus_data_address[STORE_TRIALS];
        assign stores.bus.data_address = bus_data_address[depth_index];
        wire beat_t bus_data_write_data[STORE_TRIALS];
        assign stores.bus.data_write_data = bus_data_write_data[depth_index];
        wire byte_mask_t bus_data_mask[STORE_TRIALS];
        assign stores.bus.data_mask = bus_data_mask[depth_index];
        wire coherent_lock[STORE_TRIALS];
        assign stores.coherent.lock = coherent_lock[depth_index];

        // Reset and clock only the selected cache while the driver runs its trial.
        for (genvar slot = 0; slot < STORE_TRIALS; slot++) begin : depths
            localparam int DEPTH = slot == 0 ? 0 : 1 << (slot - 1);
            wire selected = depth_index == slot;
            wire trial_clk = clk && selected && !finished[slot];
            wire trial_n_rst = n_rst && selected && !finished[slot];
            dcache_if hart();
            cache_fabric_if fabric();
            coherent_bus_if snoop();
            assign snoop.shared = 1'b0;
            assign snoop.upgrade_wait = 1'b0;
            assign snoop.lock_wait = 1'b0;
            assign snoop.snoop_command = coherence_pkg::SNOOP_NONE;
            assign snoop.snoop_address = '0;
            dcache #(.STORE_QUEUE_SIZE(DEPTH)) DUT(trial_clk, trial_n_rst, hart, fabric, snoop);
            `DCACHE_QUEUE_CHECK(DUT, hart, DEPTH, trial_clk, trial_n_rst)

            assign hart.probe_accept = selected ? stores.request.probe_accept : '0;
            assign hart.probe_address = selected ? stores.request.probe_address : '0;
            assign hart.probe_size = selected ? stores.request.probe_size : ACCESS_WORD;
            assign hart.read_enable = selected ? stores.request.read_enable : '0;
            assign hart.write_enable = selected ? stores.request.write_enable : '0;
            assign hart.lock = selected ? stores.request.lock : '0;
            assign hart.halt = selected ? stores.request.halt : '0;
            assign hart.clean = selected ? stores.request.clean : '0;
            assign hart.size = selected ? stores.request.size : ACCESS_WORD;
            assign hart.address = selected ? stores.request.address : '0;
            assign hart.write_data = selected ? stores.request.write_data : '0;
            assign request_hit[slot] = hart.hit;
            assign request_access_fault[slot] = hart.access_fault;
            assign request_read_data[slot] = hart.read_data;
            assign request_clean_done[slot] = hart.clean_done;
            assign request_flushed[slot] = hart.flushed;
            assign request_lock_wait[slot] = hart.lock_wait;
            assign request_writeback_failed[slot] = hart.writeback_failed;
            assign request_writeback_failed_line[slot] = hart.writeback_failed_line;
            assign fabric.data_read_data = selected ? stores.bus.data_read_data : '0;
            assign fabric.data_wait = selected ? stores.bus.data_wait : '0;
            assign fabric.data_error = selected ? stores.bus.data_error : '0;
            assign bus_data_read[slot] = fabric.data_read;
            assign bus_data_write[slot] = fabric.data_write;
            assign bus_data_address[slot] = fabric.data_address;
            assign bus_data_write_data[slot] = fabric.data_write_data;
            assign bus_data_mask[slot] = fabric.data_mask;
            assign coherent_lock[slot] = snoop.lock;
            assign observations[slot].cache_access = DUT.cache_access;
            assign observations[slot].cache_error = DUT.cache_error;
            assign observations[slot].capture_drain = DUT.capture_drain;
            assign observations[slot].capture_miss = DUT.capture_miss;
            assign observations[slot].drain_done = DUT.drain_done;
            assign observations[slot].draining = DUT.draining;
            assign observations[slot].forward_load = DUT.forward_load;
            assign observations[slot].hit = DUT.hit;
            assign observations[slot].probe_taken = DUT.probe_taken;
            assign observations[slot].queue_covered = DUT.queue_covered;
            assign observations[slot].queue_empty = DUT.queue_empty;
            assign observations[slot].queue_full = DUT.queue_full;
            assign observations[slot].queue_overlap = DUT.queue_overlap;
            assign observations[slot].queue_pop = DUT.queue_pop;
            assign observations[slot].queue_push = DUT.queue_push;
            assign observations[slot].state = DUT.state;
            assign observations[slot].uncached = DUT.uncached;
            assign observations[slot].head_victim_modified = DUT.cache[DUT.head_addr.idx].frames[DUT.cache[DUT.head_addr.idx].lru].state == coherence_pkg::MODIFIED;
            assign observations[slot].probe_matches_miss = DUT.probe_addr.idx == DUT.miss_addr.idx;
        end

        byte unsigned memory[BYTES];
        byte unsigned golden[BYTES];
        byte unsigned device[64];
        byte unsigned device_golden[64];
        int unsigned rng = 0;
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
        wire active = stores.bus.data_read || stores.bus.data_write;
        wire in_ram = stores.bus.data_address >= RAM && stores.bus.data_address < RAM + BYTES;
        assign stores.bus.data_wait = ZERO_WAIT ? !active : !pending || age < delay_cycles;
        assign stores.bus.data_error = inject && stores.bus.data_read && stores.bus.data_address == fail_address;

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
            stores.bus.data_read_data = '0;
            for (int b = 0; b < 8; b++) begin
                if (in_ram) begin
                    stores.bus.data_read_data[8*b +: 8] = memory[int'(stores.bus.data_address - RAM) + b];
                end
                else if (stores.bus.data_address >= IO && stores.bus.data_address < IO + 64) begin
                    stores.bus.data_read_data[8*b +: 8] = device[int'(stores.bus.data_address - IO) + b];
                end
            end
        end

        always @(posedge clk) begin
            if (n_rst && running) begin
                if (active && (!pending || ZERO_WAIT)) begin
                    assert (stores.bus.data_address[2:0] == 0 && !(stores.bus.data_read && stores.bus.data_write))
                    else begin
                        $fatal(1, "depth=%0d invalid fabric controls", depth);
                    end
                    if (!in_ram) begin
                        assert (dut.queue_empty && pushes == pops)
                        else begin
                            $fatal(1, "depth=%0d MMIO issued before older stores drained", depth);
                        end
                        assert (stores.bus.data_address == (stores.request.address & 32'hfffffff8) &&
                            stores.bus.data_write == stores.request.write_enable && stores.bus.data_read == stores.request.read_enable &&
                            stores.bus.data_mask == (byte_mask_t'((1 << width_bytes(stores.request.size)) - 1) << stores.request.address[2:0]) &&
                            (!stores.bus.data_write || stores.bus.data_write_data == (beat_t'(stores.request.write_data) << (8 * stores.request.address[2:0]))))
                        else begin
                            $fatal(1, "depth=%0d MMIO beat does not match the held hart request", depth);
                        end
                    end
                end
                if (pending || (ZERO_WAIT && active)) begin
                    assert (ZERO_WAIT || (active && stores.bus.data_address == saved_address && stores.bus.data_write == saved_write &&
                        stores.bus.data_mask == saved_mask && stores.bus.data_write_data == saved_data))
                    else begin
                        $fatal(1, "depth=%0d changed held fabric beat", depth);
                    end
                    if (!stores.bus.data_wait) begin
                        beats++;
                        if (!in_ram) begin
                            assert (stores.bus.data_address >= IO && stores.bus.data_address < IO + 64 && dut.queue_empty)
                            else begin
                                $fatal(1, "depth=%0d MMIO passed pending stores or invalid address", depth);
                            end
                            io_beats++;
                            assert (io_beats == io_expected)
                            else begin
                                $fatal(1, "depth=%0d duplicate/out-of-order MMIO beat %0d expected %0d",
                                    depth, io_beats, io_expected);
                            end
                        end
                        if (stores.bus.data_write && !stores.bus.data_error) begin
                            for (int b = 0; b < 8; b++) begin
                                if (stores.bus.data_mask[b]) begin
                                    if (in_ram) begin
                                        memory[int'(stores.bus.data_address - RAM) + b] <= stores.bus.data_write_data[8*b +: 8];
                                    end
                                    else begin
                                        device[int'(stores.bus.data_address - IO) + b] <= stores.bus.data_write_data[8*b +: 8];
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
                    delay_cycles <= (beats * 7 + depth) % 9;
                    saved_address <= stores.bus.data_address;
                    saved_data <= stores.bus.data_write_data;
                    saved_mask <= stores.bus.data_mask;
                    saved_write <= stores.bus.data_write;
                end
                if (stores.request.writeback_failed) begin
                    assert (!previous_failure && !stores.request.access_fault)
                    else begin
                        $fatal(1, "depth=%0d deferred failure pulse or precise fault", depth);
                    end
                    lost++;
                    lost_line = stores.request.writeback_failed_line;
                end
                previous_failure = stores.request.writeback_failed;
                // An unrelated demand miss takes the shared allocation path
                // before background work, even with older stores still queued.
                if (depth > 0 && dut.state == DCACHE_IDLE && stores.request.read_enable &&
                        !dut.uncached && !dut.cache_error && !(|dut.hit) && !dut.queue_overlap &&
                        !stores.request.clean && !stores.request.halt) begin
                    assert (dut.capture_miss && !dut.capture_drain)
                    else begin
                        $fatal(1, "depth=%0d drain displaced a demand load miss", depth);
                    end
                end
                pushes += int'(dut.queue_push);
                pops += int'(dut.queue_pop);
                full_stalls += int'(dut.queue_full && stores.request.write_enable && !stores.request.hit);
                bypasses += int'((dut.cache_access && stores.request.write_enable) && !dut.queue_empty);
                overlapping_hits += int'(stores.request.write_enable && (|dut.hit) && dut.queue_overlap);
                if (depth > 0 && stores.request.write_enable && dut.queue_overlap) begin
                    assert (!(dut.cache_access && stores.request.write_enable) && (!dut.queue_full || !stores.request.hit))
                    else begin
                        $fatal(1, "depth=%0d overlapping store bypassed the queue", depth);
                    end
                end
                // Store completion never waits for the tag comparison: a full
                // queue holds every store, including a hit.
                if (depth > 0 && stores.request.write_enable && dut.queue_full) begin
                    assert (!stores.request.hit)
                    else begin
                        $fatal(1, "depth=%0d store completed with a full queue", depth);
                    end
                end
                forwards += int'(stores.request.hit && dut.forward_load && depth > 0);
                partial_waits += int'(stores.request.read_enable && dut.queue_overlap && !dut.queue_covered && !stores.request.hit);
                priority_misses += int'(dut.capture_miss && !dut.queue_empty);
                dirty_drains += int'(dut.capture_drain &&
                    dut.head_victim_modified);
                drain_probes += int'(dut.probe_taken && dut.draining);
                push_probes += int'(dut.probe_taken && dut.queue_push);
                repair_probes += int'(dut.probe_taken && dut.draining && dut.probe_matches_miss);
                simultaneous_repairs += int'(dut.probe_taken && dut.drain_done && dut.probe_matches_miss);
                held_probes += int'(stores.request.probe_accept && !stores.request.hit &&
                    (stores.request.read_enable || stores.request.write_enable));
                assert (!dut.probe_taken || stores.request.hit ||
                    !(stores.request.read_enable || stores.request.write_enable))
                else begin
                    $fatal(1, "depth=%0d probe took effect while an enabled access did not hit", depth);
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
                    $fatal(1, "depth=%0d timeout address=%h state=%0d", depth, address, dut.state);
                end
            end
            while (!stores.request.hit && !stores.request.access_fault);
            assert (stores.request.access_fault == fault && !(stores.request.hit && stores.request.access_fault))
            else begin
                $fatal(1, "depth=%0d address=%h fault=%b expected=%b", depth, address, stores.request.access_fault, fault);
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
                    assert (stores.request.read_data == wanted)
                    else begin
                        $fatal(1, "depth=%0d op=%0d address=%h size=%0d load=%h expected=%h",
                            depth, operations, address, size, stores.request.read_data, wanted);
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
            stores.request.probe_address = address;
            stores.request.probe_size = size;
            stores.request.probe_accept = 1;
            if (outstanding) begin
                outstanding = 0;
                complete_access(outstanding_address, outstanding_size, outstanding_write, outstanding_value,
                    outstanding_fault);
                if (outstanding_fault) begin
                    // The faulting edge ignores the probe. Releasing the access
                    // lets the probe take effect on the next edge.
                    @(posedge clk);
                    #1;
                    stores.request.read_enable = 0;
                    stores.request.write_enable = 0;
                    fault_probes++;
                end
            end
            @(posedge clk);
            #1;
            stores.request.probe_accept = 0;
            stores.request.address = address;
            stores.request.size = size;
            stores.request.write_data = value;
            stores.request.write_enable = write_access;
            stores.request.read_enable = !write_access;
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
        // low and stores.coherent.lock high until the locked write completes, including
        // while that write waits for a refill. After completion it keeps
        // stores.coherent.lock high until lock_wait rises, and lock_wait rises only once
        // the write has left the store queue.
        always @(posedge clk) begin
            if (n_rst && running) begin
                if (!stores.request.lock) begin
                    lock_granted_seen = 0;
                    locked_write_completed = 0;
                end
                else begin
                    if (!stores.request.lock_wait) begin
                        lock_granted_seen = 1;
                    end
                    if (lock_granted_seen && !locked_write_completed) begin
                        assert (stores.coherent.lock && !stores.request.lock_wait)
                        else begin
                            $fatal(1, "depth=%0d released line exclusion before the locked write completed lock=%b lock_wait=%b",
                                depth, stores.coherent.lock, stores.request.lock_wait);
                        end
                        locked_write_stalls += int'(stores.request.write_enable && !stores.request.hit);
                        locked_write_completed = stores.request.write_enable && stores.request.hit;
                        locked_writes += int'(locked_write_completed);
                    end
                    else if (locked_write_completed && !stores.request.lock_wait) begin
                        assert (stores.coherent.lock)
                        else begin
                            $fatal(1, "depth=%0d released line exclusion before the locked write reached the line", depth);
                        end
                        queued_locked_edges++;
                    end
                    else if (locked_write_completed) begin
                        assert (dut.queue_empty)
                        else begin
                            $fatal(1, "depth=%0d lock_wait rose while the locked store was still queued", depth);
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
            stores.request.address = address;
            stores.request.lock = 1'b1;
            cycles = 0;
            do begin
                @(negedge clk);
                cycles++;
                assert (cycles < 1000)
                else begin
                    $fatal(1, "depth=%0d lock at %h never granted", depth, address);
                end
            end
            while (stores.request.lock_wait);
            if (read_first) begin
                access(address, ACCESS_WORD, 0);
            end
            access(address, ACCESS_WORD, 1, value);
            idle();
            cycles = 0;
            while (!stores.request.lock_wait) begin
                @(negedge clk);
                cycles++;
                assert (cycles < 1000)
                else begin
                    $fatal(1, "depth=%0d locked write at %h never reached the line", depth, address);
                end
            end
            stores.request.lock = 1'b0;
            @(negedge clk);
        endtask

        task automatic idle(input int cycles = 0);
            @(posedge clk);
            #1;
            stores.request.read_enable = 0;
            stores.request.write_enable = 0;
            repeat (cycles + 1) begin
                @(negedge clk);
            end
        endtask

        task automatic check_memory;
            for (int i = 0; i < BYTES; i++) begin
                assert (memory[i] == golden[i])
                else begin
                    $fatal(1, "depth=%0d memory byte %h got %h expected %h", depth, RAM + 32'(i), memory[i], golden[i]);
                end
            end
            for (int i = 0; i < 64; i++) begin
                assert (device[i] == device_golden[i])
                else begin
                    $fatal(1, "depth=%0d MMIO byte %0d mismatch", depth, i);
                end
            end
            assert (io_beats == io_expected && pushes == pops)
            else begin
                $fatal(1, "depth=%0d outstanding stores/device accesses", depth);
            end
        endtask

        task automatic maintenance(input bit terminal = 0);
            int cycles;
            idle();
            stores.request.clean = !terminal;
            stores.request.halt = terminal;
            clean_pending += int'(!terminal && !dut.queue_empty);
            halt_pending += int'(terminal && !dut.queue_empty);
            cycles = 0;
            do begin
                @(negedge clk);
                cycles++;
                assert (cycles < 5000 + SCAN_EDGES && !stores.request.access_fault)
                else begin
                    $fatal(1, "depth=%0d maintenance timeout/fault", depth);
                end
            end
            while (!(terminal ? stores.request.flushed : stores.request.clean_done));
            check_memory();
            repeat (3) begin
                @(negedge clk);
                assert (!active && (terminal ? stores.request.flushed : stores.request.clean_done))
                else begin
                    $fatal(1, "depth=%0d repeated maintenance", depth);
                end
            end
            if (!terminal) begin
                stores.request.clean = 0;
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
            stores.request.probe_address = first;
            stores.request.probe_size = ACCESS_WORD;
            stores.request.probe_accept = 1;
            idle();
            cycles = 0;
            while (dut.state != DCACHE_WB_READ) begin
                @(negedge clk);
                cycles++;
                assert (cycles < 100)
                else begin
                    $fatal(1, "depth=%0d did not start the directed dirty eviction", depth);
                end
            end
            repeat (4) begin
                @(posedge clk);
                #1;
                assert (dut.state == DCACHE_WB_READ && !active)
                else begin
                    $fatal(1, "depth=%0d started a write-back while the read port was occupied", depth);
                end
            end
            @(negedge clk);
            stores.request.probe_accept = 0;
            cycles = 0;
            // One edge reads the upper beat; the next launches the low beat.
            do begin
                @(posedge clk);
                #1;
                cycles++;
                assert (cycles <= 2)
                else begin
                    $fatal(1, "depth=%0d did not resume after releasing the read port", depth);
                end
            end
            while (dut.state != DCACHE_WB_LOW);
            assert (stores.bus.data_write && !stores.bus.data_address[3])
            else begin
                $fatal(1, "depth=%0d started with the wrong writeback beat", depth);
            end
            while (stores.bus.data_wait) begin
                @(negedge clk);
            end
            @(posedge clk);
            #1;
            assert (dut.state == DCACHE_WB_HIGH && stores.bus.data_write &&
                stores.bus.data_address[3])
            else begin
                $fatal(1, "depth=%0d left a gap between writeback beats", depth);
            end
            cycles = 0;
            while (!dut.queue_empty || dut.state != DCACHE_IDLE) begin
                @(negedge clk);
                cycles++;
                assert (cycles < 100)
                else begin
                    $fatal(1, "depth=%0d directed dirty eviction did not drain", depth);
                end
            end
            maintenance();
        endtask

        task automatic run_trial;
            int before_count;
            int reported;
            int offset;
            int size_code;
            access_size_t size;
            word_t address;
            word_t failed_original;
            rng = 32'h349abc71 ^ depth;
            age = 0;
            delay_cycles = 0;
            pending = 0;
            beats = 0;
            io_beats = 0;
            io_expected = 0;
            lost = 0;
            previous_failure = 0;
            inject = 0;
            fail_address = 0;
            pushes = 0;
            pops = 0;
            full_stalls = 0;
            bypasses = 0;
            overlapping_hits = 0;
            forwards = 0;
            partial_waits = 0;
            priority_misses = 0;
            dirty_drains = 0;
            repair_probes = 0;
            simultaneous_repairs = 0;
            drain_probes = 0;
            push_probes = 0;
            clean_pending = 0;
            halt_pending = 0;
            operations = 0;
            held_probes = 0;
            fault_probes = 0;
            outstanding = 0;
            lock_granted_seen = 0;
            locked_write_completed = 0;
            locked_writes = 0;
            locked_write_stalls = 0;
            queued_locked_edges = 0;
            if (SPAN > limit) begin
                $display("SKIP: stores DEPTH=%0d: %0d sets need %0d bytes of %s; it holds %0d",
                    depth, NUM_SETS, SPAN, limit_name(depth > 0), limit);
                skipped[depth_index] = 1;
                return;
            end
            for (int i = 0; i < BYTES; i++) begin
                memory[i] = 8'((i * 37) ^ (i >> 3));
                golden[i] = memory[i];
            end
            for (int i = 0; i < 64; i++) begin
                device[i] = 8'(i) ^ 8'h59;
                device_golden[i] = device[i];
            end
            stores.request.probe_accept = 0;
            stores.request.probe_address = RAM;
            stores.request.probe_size = ACCESS_WORD;
            stores.request.read_enable = 0;
            stores.request.write_enable = 0;
            stores.request.lock = 1'b0;
            stores.request.halt = 0;
            stores.request.clean = 0;
            stores.request.size = ACCESS_WORD;
            stores.request.address = RAM;
            stores.request.write_data = 0;
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1;

            // A resident store passes unrelated queued misses; a full queue must
            // instead stall another miss until the oldest entry has drained.
            access(RAM, ACCESS_WORD, 0);
            for (int i = 0; i < depth; i++) begin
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
            if (depth > 0) begin
                while (dut.state != DCACHE_FILL_LOW) begin
                    @(negedge clk);
                end
            end
            access(RAM + 64, ACCESS_WORD, 0);
            access(RAM + 64 + 2 * SET_STRIDE, ACCESS_WORD, 0);
            maintenance();

            // Capture a probe for the installed line on the drain's last
            // refill edge; repair must use this probe rather than the old MEM address.
            if (depth > 0) begin
                access(RAM + 5888, ACCESS_WORD, 1, 32'h76543210);
                idle(2);
                while (!(dut.state == DCACHE_FILL_HIGH && !stores.bus.data_wait)) begin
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
                access(address, ACCESS_WORD, 1, 32'hdeadbeef, depth == 0);
                if (depth > 0) begin
                    idle(2);
                    access(address + 16, ACCESS_WORD, 0);
                    idle(80);
                    assert (lost == reported + 1 && lost_line == address && dut.queue_empty)
                    else begin
                        $fatal(1, "depth=%0d drain error count/line/pop", depth);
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
                    $fatal(1, "depth=%0d demand fault reported as deferred failure", depth);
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
                $fatal(1, "depth=%0d probe across a demand fault: lost=%0d fault_probes=%0d", depth, lost - reported,
                    fault_probes);
            end

            if (depth > 0) begin
                preempt_writeback_reads();
            end

            // The SC misses: without a queue its write waits for the refill under
            // the lock; with a queue it completes into the queue and the lock lasts
            // through the drain. The AMO's read refills, then its write hits.
            locked_atomic(RAM + 7424, 0, 32'h5c0ffee5);
            locked_atomic(RAM + 7936, 1, 32'ha70a70a7);
            assert (locked_writes == 2 && (depth > 0 || locked_write_stalls > 0) &&
                (depth == 0 || queued_locked_edges > 0))
            else begin
                $fatal(1, "depth=%0d locked coverage writes=%0d stalls=%0d queued=%0d", depth, locked_writes,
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
            if (depth > 0) begin
                assert (pushes > before_count && full_stalls > 0 && (bypasses > 0 || depth == 1) &&
                    overlapping_hits > 0 && forwards > 0 && partial_waits > 0 &&
                    priority_misses > 0 && dirty_drains > 0 && repair_probes > 0 &&
                    simultaneous_repairs > 0 && drain_probes > 0 && push_probes > 0 && clean_pending > 0 && halt_pending > 0)
                else begin
                    $fatal(1, "depth=%0d missing coverage full=%0d bypass=%0d overlap=%0d forward=%0d partial=%0d demand=%0d dirty=%0d repair=%0d",
                        depth, full_stalls, bypasses, overlapping_hits, forwards, partial_waits, priority_misses, dirty_drains, repair_probes);
                end
            end
            $display("CASE stores DEPTH=%0d operations=%0d beats=%0d pushes=%0d full=%0d bypass=%0d overlap=%0d forward=%0d partial=%0d demand=%0d dirty=%0d repair=%0d",
                depth, operations, beats, pushes, full_stalls, bypasses, overlapping_hits,
                forwards, partial_waits, priority_misses, dirty_drains, repair_probes);
            assert (held_probes > 0)
            else begin
                $fatal(1, "depth=%0d no probe waited on an access that missed", depth);
            end
            $display("PROBES DEPTH=%0d during_drain=%0d push_on_capture=%0d held=%0d", depth, drain_probes, push_probes,
                held_probes);
        endtask

        initial begin
            for (int slot = 0; slot < STORE_TRIALS; slot++) begin
                depth_index = slot;
                depth = slot == 0 ? 0 : 1 << (slot - 1);
                limit = depth > 0 ? INSTALLED_BYTES : CACHEABLE_BYTES;
                trial_start = $time;
                run_trial();
                n_rst = 0;
                finished[slot] = 1;
                @(negedge clk);
            end
        end

        always @(negedge clk) begin
            if (running && $time - trial_start >= 10000000 + 100 * SCAN_NS) begin
                $fatal(1, "D-cache store queue timeout");
            end
        end
