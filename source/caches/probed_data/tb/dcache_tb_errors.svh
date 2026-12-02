// A dcache with its store queue disabled receives failed fabric beats. The fixture checks
// refill faults and lost dirty writebacks through reset.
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
        localparam word_t RAM_BASE = memory_map_pkg::RAM_BASE;
        localparam word_t DEVICE = 32'h40000000; // uncached; never cacheable
        localparam beat_t DEVICE_DATA = 64'h01234567_89abcdef;
        localparam int LINE_BYTES = 1 << (DBLK_W + DBYT_W);

        localparam int SET_STRIDE = NUM_SETS * LINE_BYTES;
        localparam bit FITS = 12 * SET_STRIDE_BYTES <= CACHEABLE_BYTES;
        localparam int MODEL_WORDS = FITS ? int'(12 * SET_STRIDE_BYTES / 4) : 4;
        localparam word_t CLEAN_LINE = 8 * SET_STRIDE + 5 * LINE_BYTES;
        localparam word_t HALT_LINE = 8 * SET_STRIDE + 7 * LINE_BYTES;

        // Memory agent: each beat completes two cycles after it appears. A write
        // updates memory only when it succeeds.
        word_t memory[0:MODEL_WORDS-1];
        logic pending = 0;
        int age = 0;
        logic fail_read = 0; // fail matching refill and uncached read beats
        logic fail_write = 0; // fail matching write-back beats
        logic fail_all = 0; // match every address instead of fail_address
        word_t fail_address; // beat address to fail
        wire active = errors.bus.data_read || errors.bus.data_write;
        wire in_ram = errors.bus.data_address - RAM_BASE < MODEL_WORDS * 4;
        wire [31:0] index = (errors.bus.data_address - RAM_BASE) >> 2;
        assign errors.bus.data_wait = !pending || age < 2;
        // Error is meaningful only at completion. Toggle it while stalled to
        // expose a report that depends on a response before its capture edge.
        assign errors.bus.data_error = errors.bus.data_wait ? !clk :
            active && (fail_all || errors.bus.data_address == fail_address) &&
                (errors.bus.data_write ? fail_write : fail_read);
        assign errors.bus.data_read_data = !active ? 64'hbad1_bad1_bad1_bad1 :
            in_ram ? {memory[index + 1], memory[index]} : DEVICE_DATA;

        always @(posedge clk) begin
            if (n_rst) begin
                if (pending && !errors.bus.data_wait) begin
                    if (errors.bus.data_write && !errors.bus.data_error && in_ram) begin
                        memory[index] <= errors.bus.data_write_data[31:0];
                        memory[index + 1] <= errors.bus.data_write_data[63:32];
                    end
                    pending <= 0;
                end
                else if (pending) begin
                    age <= age + 1;
                end
                else if (active) begin
                    pending <= 1;
                    age <= 0;
                end
            end
        end

        int lost = 0;
        word_t lost_line;

        always @(posedge clk) begin
            if (n_rst && errors.request.writeback_failed) begin
                lost <= lost + 1;
                lost_line <= errors.request.writeback_failed_line;
            end
        end

        logic expected_failed = 0;
        word_t expected_line = '0;
        int captured_losses = 0;

        task automatic check_report;
            assert (errors.request.writeback_failed === expected_failed &&
                errors.request.writeback_failed_line === expected_line)
            else begin
                $fatal(1, "Registered report pulse=%b line=%h, expected pulse=%b line=%h",
                    errors.request.writeback_failed, errors.request.writeback_failed_line, expected_failed, expected_line);
            end
        endtask

        // Sample the completed beat before the cache advances its request/FSM.
        // Check after that edge and halfway through the cycle, when the memory
        // agent's wait/error and the outbound address can already differ.
        always @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                expected_failed = 0;
                expected_line = '0;
            end
            else begin
                expected_failed = (errors.DUT.state == DCACHE_WB_LOW || errors.DUT.state == DCACHE_WB_HIGH) &&
                    errors.bus.data_write && !errors.bus.data_wait && errors.bus.data_error;
                if (expected_failed) begin
                    expected_line = (errors.bus.data_address / LINE_BYTES) * LINE_BYTES;
                    captured_losses++;
                end
            end
            #1;
            check_report();
        end

        always @(negedge clk) begin
            #1;
            check_report();
        end

        // Accept an EX probe, then present the MEM access it belongs to.
        task automatic start(input word_t address, input bit write_access, input word_t value);
            @(negedge clk);
            errors.request.probe_address = address;
            errors.request.probe_accept = 1;
            @(posedge clk);
            #1;
            errors.request.probe_accept = 0;
            errors.request.address = address;
            errors.request.size = ACCESS_WORD;
            errors.request.write_data = value;
            errors.request.write_enable = write_access;
            errors.request.read_enable = !write_access;
        endtask

        // Wait for hit or access_fault, let it complete at the next edge, then
        // withdraw the access.
        task automatic complete(output bit faulted, output word_t data);
            int cycles;
            cycles = 0;
            forever begin
                #1;
                if (errors.request.hit || errors.request.access_fault) begin
                    break;
                end

                @(posedge clk);
                cycles++;
                assert (cycles < 200)
                else begin
                    $fatal(1, "Access never completed at %h", errors.request.address);
                end
            end
            assert (!(errors.request.hit && errors.request.access_fault))
            else begin
                $fatal(1, "hit and access_fault together");
            end

            faulted = errors.request.access_fault;
            data = errors.request.read_data;
            @(posedge clk);
            @(negedge clk);
            errors.request.read_enable = 0;
            errors.request.write_enable = 0;
        endtask

        task automatic access(input word_t address, input bit write_access, input word_t value,
                input bit expect_fault, input word_t expect_data = 0);
            bit faulted;
            word_t data;
            start(address, write_access, value);
            complete(faulted, data);
            assert (faulted == expect_fault && (faulted || write_access || data == expect_data))
            else begin
                $fatal(1, "Access %h: fault=%0d data=%h, expected fault=%0d data=%h",
                    address, faulted, data, expect_fault, expect_data);
            end
        endtask

        // Inspect installed lines independently of the synchronous probe ports.
        task automatic check_resident(input word_t address, input bit expected, input string what);
            assert (resident(errors.DUT.cache, address) == expected)
            else begin
                $fatal(1, "%s: line %h resident=%0d", what, address, resident(errors.DUT.cache, address));
            end
        endtask

        function automatic int dirty_lines();
            int count;
            count = 0;
            for (int set_idx = 0; set_idx < NUM_SETS; set_idx++) begin
                for (int way = 0; way < 2; way++) begin
                    count += int'(errors.DUT.cache[set_idx].frames[way].state == coherence_pkg::MODIFIED);
                end
            end
            return count;
        endfunction

        initial begin : run_errors
            int reported;
            assert (DWAYS == 2 && LINE_BYTES == 16)
            else begin
                $fatal(1, "D-cache error fixture needs the RTL's two ways and 16-byte lines");
            end
            if (!FITS) begin
                $display("SKIP: errors: %0d sets need 12 set strides (%0d bytes) of cacheable RAM; the window holds %0d",
                    NUM_SETS, 12 * SET_STRIDE_BYTES, CACHEABLE_BYTES);
                skipped = 1'b1;
                done = 1'b1;
                disable run_errors;
            end
            assert (((LINE_BYTES + SET_STRIDE) / LINE_BYTES) % NUM_SETS == 1 &&
                ((LINE_BYTES + 2 * SET_STRIDE) / LINE_BYTES) % NUM_SETS == 1 &&
                SET_STRIDE > LINE_BYTES)
            else begin
                $fatal(1, "Victim stimulus must share a set with distinct tags");
            end
            for (int i = 0; i < MODEL_WORDS; i++) begin
                memory[i] = 32'h44332211 ^ (32'(i) << 16);
            end
            errors.request.probe_accept = 0;
            errors.request.probe_address = RAM_BASE;
            errors.request.read_enable = 0;
            errors.request.write_enable = 0;
            errors.request.lock = 1'b0;
            errors.request.halt = 0;
            errors.request.clean = 0;
            errors.request.size = ACCESS_WORD;
            errors.request.address = RAM_BASE;
            errors.request.write_data = 0;
            repeat (2) begin
                @(negedge clk);
            end

            n_rst = 1;

            // A failed low refill beat faults the load and installs nothing.
            fail_read = 1;
            fail_address = RAM_BASE + 8 * SET_STRIDE;
            access(RAM_BASE + 8 * SET_STRIDE, 0, 0, 1);
            check_resident(RAM_BASE + 8 * SET_STRIDE, 0, "Failed refill");

            fail_read = 0;
            access(RAM_BASE + 8 * SET_STRIDE, 0, 0, 0, memory[8 * SET_STRIDE / 4]);

            // A failed high beat also invalidates the victim, whose low words it
            // has already replaced. Capacity-stride addresses share set 1 with distinct tags.
            access(RAM_BASE + 16, 0, 0, 0, memory[4]);
            access(RAM_BASE + (LINE_BYTES + SET_STRIDE), 0, 0, 0, memory[(LINE_BYTES + SET_STRIDE) / 4]);
            fail_read = 1;
            fail_address = RAM_BASE + (LINE_BYTES + 2 * SET_STRIDE) + 8;
            access(RAM_BASE + (LINE_BYTES + 2 * SET_STRIDE), 0, 0, 1);
            check_resident(RAM_BASE + 16, 0, "Half-replaced victim");
            check_resident(RAM_BASE + (LINE_BYTES + 2 * SET_STRIDE), 0, "Failed upper refill");
            check_resident(RAM_BASE + (LINE_BYTES + SET_STRIDE), 1, "Other way");

            // An uncached error response faults; a good one completes with data.
            fail_address = DEVICE;
            access(DEVICE, 0, 0, 1);
            fail_read = 0;
            access(DEVICE, 0, 0, 0, DEVICE_DATA[31:0]);

            // A failed eviction (low beat) drops the dirty victim and the load
            // that caused it completes. Capacity-stride addresses share set 2 mod NUM_SETS
            // with distinct tags; with two sets, the earlier refill's clean line is the first victim.
            access(RAM_BASE + 32, 1, 32'h11111111, 0);
            access(RAM_BASE + (2 * LINE_BYTES + SET_STRIDE), 1, 32'h22222222, 0);
            fail_write = 1;
            fail_address = RAM_BASE + 32;
            reported = lost;
            access(RAM_BASE + (2 * LINE_BYTES + 2 * SET_STRIDE), 0, 0, 0, memory[(2 * LINE_BYTES + 2 * SET_STRIDE) / 4]);
            @(negedge clk);
            assert (lost == reported + 1 && lost_line == RAM_BASE + 32 && memory[8] != 32'h11111111)
            else begin
                $fatal(1, "Failed eviction: reports=%0d line=%h", lost - reported, lost_line);
            end

            check_resident(RAM_BASE + 32, 0, "Failed eviction");

            // A failed upper beat leaves the accepted lower beat in memory. The
            // three addresses share set 3 mod NUM_SETS with distinct tags; with two sets,
            // the first is the resident "Other way" line.
            access(RAM_BASE + (3 * LINE_BYTES), 1, 32'h33333333, 0);
            access(RAM_BASE + (3 * LINE_BYTES + SET_STRIDE), 1, 32'h44444444, 0);
            fail_address = RAM_BASE + (3 * LINE_BYTES) + 8;
            reported = lost;
            access(RAM_BASE + (3 * LINE_BYTES + 2 * SET_STRIDE), 0, 0, 0, memory[(3 * LINE_BYTES + 2 * SET_STRIDE) / 4]);
            @(negedge clk);
            assert (lost == reported + 1 && lost_line == RAM_BASE + (3 * LINE_BYTES) && memory[3 * LINE_BYTES / 4] == 32'h33333333)
            else begin
                $fatal(1, "Failed upper write-back: reports=%0d line=%h", lost - reported, lost_line);
            end

            check_resident(RAM_BASE + (3 * LINE_BYTES), 0, "Failed upper write-back");

            // Clean finishes under persistent write errors, dropping every dirty
            // line once, and the cache resumes service afterwards.
            fail_all = 1;
            access(RAM_BASE + CLEAN_LINE, 1, 32'h55555555, 0, 0);
            reported = lost;
            begin
                int dirty;
                int cycles;
                dirty = dirty_lines();
                @(negedge clk);
                errors.request.clean = 1;
                cycles = 0;
                do begin
                    @(negedge clk);
                    cycles++;
                    assert (cycles < 2000 + SCAN_EDGES)
                    else begin
                        $fatal(1, "Clean did not finish under write errors");
                    end
                end
                while (!errors.request.clean_done);
                assert (dirty > 0 && lost == reported + dirty && dirty_lines() == 0)
                else begin
                    $fatal(1, "Clean dropped %0d of %0d dirty lines", lost - reported, dirty);
                end

                errors.request.clean = 0;
            end
            access(RAM_BASE + CLEAN_LINE, 0, 0, 0, memory[CLEAN_LINE / 4]);

            access(RAM_BASE + HALT_LINE, 1, 32'h66666666, 0);
            reported = lost;
            @(negedge clk);
            errors.request.halt = 1;
            begin
                int cycles;
                cycles = 0;
                while (!errors.request.flushed) begin
                    @(negedge clk);
                    cycles++;
                    assert (cycles < 2000 + SCAN_EDGES)
                    else begin
                        $fatal(1, "Halt flush did not finish under write errors");
                    end
                end
            end
            assert (lost == reported + 1 && dirty_lines() == 0)
            else begin
                $fatal(1, "Halt flush reports=%0d", lost - reported);
            end

            assert (captured_losses == lost)
            else begin
                $fatal(1, "Completed losses=%0d reports=%0d", captured_losses, lost);
            end

            // Assert reset between edges while the address still names a loss.
            #2;
            n_rst = 0;
            #1;
            assert (!errors.request.writeback_failed && errors.request.writeback_failed_line == 0)
            else begin
                $fatal(1, "Asynchronous reset left a write-back error report");
            end

            done = 1'b1;
        end

        // The case runs two maintenance scans.
        initial begin
            #(200000 + 2 * SCAN_NS);
            if (!done) begin
                $fatal(1, "D-cache error test timeout");
            end
        end
