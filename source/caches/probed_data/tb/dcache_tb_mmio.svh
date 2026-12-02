// A dcache with the configured queue depth drives a stalled MMIO target. Check the device
// beats, side effects and RAM isolation.
// Run: make sim source/caches/probed_data/component.toml BENCH=dcache_tb

        logic done = 1'b0;

        localparam word_t LINE_ADDRESS = 32'h80000100;
        localparam word_t DEVICE_ADDRESS = 32'h40010000; // GPIO_A, outside cacheable RAM.
        localparam word_t STORED = 32'h13579bdf;

        logic clk = 0;
        logic n_rst = 0;
        always #5 clk = ~clk;
        dcache_if request();
        cache_fabric_if bus();
        coherent_bus_if coherent();
        assign coherent.shared = 1'b0;
        assign coherent.upgrade_wait = 1'b0;
        assign coherent.lock_wait = 1'b0;
        assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
        assign coherent.snoop_address = '0;
        dcache dut(clk, n_rst, request, bus, coherent);
        `DCACHE_QUEUE_CHECK(dut, request, STORE_QUEUE_SIZE, clk, n_rst)
        logic [63:0] ram [128];
        logic [63:0] device = 64'hfedcba98_76543210;
        logic [63:0] saved_data;
        logic [31:0] saved_address;
        logic [7:0] saved_mask;
        logic saved_write;
        int delay_left = 0; // wait cycles already spent on the current beat
        int transactions = 0; // completed fabric beats
        int device_transactions = 0; // completed beats outside cacheable RAM
        wire active = mmio.bus.data_read || mmio.bus.data_write;
        wire is_ram = memory_map_pkg::is_cacheable(mmio.bus.data_address);
        assign mmio.bus.data_wait = !active || delay_left != 3;
        assign mmio.bus.data_error = 0;
        assign mmio.bus.data_read_data = is_ram ? ram[mmio.bus.data_address[9:3]] : device;

        always @(posedge clk) begin
            if (!n_rst) begin
                delay_left <= 0;
            end
            else begin
                if (active) begin
                    if (delay_left == 0) begin
                        saved_address <= mmio.bus.data_address;
                        saved_data <= mmio.bus.data_write_data;
                        saved_mask <= mmio.bus.data_mask;
                        saved_write <= mmio.bus.data_write;
                    end
                    else begin
                        assert({mmio.bus.data_address,mmio.bus.data_write_data,mmio.bus.data_mask,mmio.bus.data_write} ==
                            {saved_address,saved_data,saved_mask,saved_write})
                        else begin
                            $fatal(1, "request changed under backpressure");
                        end
                    end
                    if (mmio.bus.data_wait) begin
                        delay_left <= delay_left + 1;
                    end
                    else begin
                        delay_left <= 0;
                        transactions <= transactions + 1;
                        if (!is_ram) begin
                            device_transactions <= device_transactions + 1;
                        end
                        if (mmio.bus.data_write) begin
                            for (int byte_lane=0; byte_lane<8; byte_lane++) begin
                                if (mmio.bus.data_mask[byte_lane]) begin
                                    if (is_ram) begin
                                        ram[mmio.bus.data_address[9:3]][8*byte_lane+:8] <= mmio.bus.data_write_data[8*byte_lane+:8];
                                    end
                                    else begin
                                        device[8*byte_lane+:8] <= mmio.bus.data_write_data[8*byte_lane+:8];
                                    end
                                end
                            end
                        end
                        else begin
                            if (!is_ram) begin
                                for (int byte_lane = 0; byte_lane < 8; byte_lane++) begin
                                    if (mmio.bus.data_mask[byte_lane]) begin
                                        device[8*byte_lane +: 8] <= device[8*byte_lane +: 8] ^ 8'h01;
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end

        // Probe, then hold one access until hit, following dcache_if.vh. An
        // uncached access issues one beat, so the fabric must stay
        // idle afterwards; a cacheable store can still drain from the queue.
        task automatic issue(input word_t address,
            input access_size_t size,
            input bit write,
            input word_t value,
            input word_t expected);
            int before_devices;
            int access_bytes;
            logic [7:0] expected_mask;
            logic [63:0] before_device;
            logic [63:0] expected_device;
            logic [63:0] shifted_value;
            access_bytes = size == ACCESS_BYTE ? 1 : size == ACCESS_HALF ? 2 : 4;
            expected_mask = 8'((1 << access_bytes) - 1) << address[2:0];
            shifted_value = 64'(value) << (8 * address[2:0]);
            before_devices = device_transactions;
            before_device = device;
            expected_device = before_device;
            if (write) begin
                for (int lane = 0; lane < 8; lane++) begin
                    if (expected_mask[lane]) begin
                        expected_device[8*lane +: 8] = shifted_value[8*lane +: 8];
                    end
                end
            end
            else begin
                for (int lane = 0; lane < 8; lane++) begin
                    if (expected_mask[lane]) begin
                        expected_device[8*lane +: 8] = before_device[8*lane +: 8] ^ 8'h01;
                    end
                end
            end
            @(negedge clk);
            mmio.request.probe_address = address;
            mmio.request.probe_size = size;
            mmio.request.probe_accept = 1;
            @(negedge clk);
            mmio.request.probe_accept = 0;
            mmio.request.address = address;
            mmio.request.size = size;
            mmio.request.write_enable = write;
            mmio.request.read_enable = !write;
            mmio.request.write_data = value;
            for (int cycle=0; cycle<200; cycle++) begin
                @(posedge clk);
                if (!memory_map_pkg::is_cacheable(address) && active) begin
                    assert (mmio.bus.data_mask == expected_mask &&
                        mmio.bus.data_address == (address & ~32'd7) &&
                        mmio.bus.data_write == write && mmio.bus.data_read == !write)
                    else begin
                        $fatal(1, "MMIO address, direction or byte mask differs from the hart access");
                    end
                    if (write) begin
                        for (int lane = 0; lane < 8; lane++) begin
                            if (expected_mask[lane]) begin
                                assert (mmio.bus.data_write_data[8*lane +: 8] == shifted_value[8*lane +: 8])
                                else begin
                                    $fatal(1, "MMIO store payload occupies the wrong byte lane");
                                end
                            end
                        end
                    end
                end
                if (mmio.request.access_fault) begin
                    $fatal(1, "access %h completed with access_fault", address);
                end

                if (mmio.request.hit) begin
                    if (!write) begin
                        assert(mmio.request.read_data == expected)
                        else begin
                            $fatal(1, "load %h: got %h expected %h", address,mmio.request.read_data,expected);
                        end
                    end
                    break;
                end
                if (cycle == 199) begin
                    $fatal(1, "request timed out");
                end
            end
            @(negedge clk);
            mmio.request.read_enable = 0;
            mmio.request.write_enable = 0;
            repeat (3) begin
                @(negedge clk);
            end

            if (!memory_map_pkg::is_cacheable(address)) begin
                assert (!active && device_transactions == before_devices + 1)
                else begin
                    $fatal(1, "MMIO access must complete exactly one fabric beat");
                end
                assert (device === expected_device)
                else begin
                    $fatal(1, "MMIO changed sibling bytes or repeated a read side effect");
                end
            end
        endtask

        // Wait until queued stores have entered the cache and no beat is active.
        task automatic wait_quiet();
            for (int cycle=0; cycle<200; cycle++) begin
                @(negedge clk);
                if (mmio.dut.queue_empty && !active) begin
                    return;
                end
            end
            $fatal(1, "store queue did not drain");
        endtask

        initial begin
            int before_count;
            word_t expected;
            daddr_t line;
            logic [$bits(mmio.dut.cache)-1:0] snapshot;
            bit dirty_resident;
            foreach(ram[i]) begin
                ram[i] = 0;
            end

            mmio.request.probe_accept = 0;
            mmio.request.probe_address = 0;
            mmio.request.probe_size = ACCESS_WORD;
            mmio.request.read_enable = 0;
            mmio.request.write_enable = 0;
            mmio.request.lock = 1'b0;
            mmio.request.address = 0;
            mmio.request.size = ACCESS_WORD;
            mmio.request.write_data = 0;
            mmio.request.halt = 0;
            mmio.request.clean = 0;
            repeat (3) begin
                @(negedge clk);
            end

            n_rst = 1;
            // Allocate a dirty RAM line at LINE_ADDRESS, then preserve its complete metadata
            // while device bytes at GPIO_A complete as individual uncached beats.
            issue(LINE_ADDRESS, ACCESS_WORD, 1, STORED, 0);
            wait_quiet();
            assert(transactions == 2)
            else begin
                $fatal(1, "cached allocation must refill one line in two beats");
            end
            snapshot = mmio.dut.cache;
            line = daddr_t'(LINE_ADDRESS);
            dirty_resident = 0;
            for (int way=0; way<DWAYS; way++) begin
                if (mmio.dut.cache[line.idx].frames[way].state == coherence_pkg::MODIFIED &&
                        mmio.dut.cache[line.idx].frames[way].tag == line.tag) begin
                    dirty_resident = mmio.dut.cache[line.idx].frames[way].data[line.woff] == STORED;
                end
            end
            assert(dirty_resident)
            else begin
                $fatal(1, "store did not leave a valid dirty line");
            end
            for (int offset=0; offset<8; offset++) begin
                before_count = transactions;
                issue(DEVICE_ADDRESS+32'(offset), ACCESS_BYTE, 1, 32'h20+32'(offset), 0);
                assert(transactions == before_count+1)
                else begin
                    $fatal(1, "store must be one beat");
                end
                before_count = transactions;
                issue(DEVICE_ADDRESS+32'(offset), ACCESS_BYTE, 0, 0, 32'h20+32'(offset));
                assert(transactions == before_count+1)
                else begin
                    $fatal(1, "read must be one beat");
                end
            end
            for (int offset=0; offset<8; offset+=2) begin
                expected = 32'(device >> (8*offset)) & 'hffff;
                issue(DEVICE_ADDRESS+32'(offset), ACCESS_HALF, 0, 0, expected);
            end
            for (int offset = 0; offset < 8; offset += 4) begin
                expected = 32'(device >> (8 * offset));
                issue(DEVICE_ADDRESS + 32'(offset), ACCESS_WORD, 0, 0, expected);
            end
            assert(mmio.dut.cache === snapshot)
            else begin
                $fatal(1, "MMIO changed cached data/metadata");
            end
            before_count = transactions;
            // The dirty line is still resident: reading it back needs no fabric beat.
            issue(LINE_ADDRESS, ACCESS_WORD, 0, 0, STORED);
            assert(transactions == before_count)
            else begin
                $fatal(1, "MMIO evicted RAM");
            end
            before_count = device_transactions;
            mmio.request.halt = 1;
            wait(mmio.request.flushed);
            repeat(3) begin
                @(negedge clk);
            end

            assert(device_transactions == before_count && ram[LINE_ADDRESS[9:3]][31:0] == STORED)
            else begin
                $fatal(1, "flush touched device or lost RAM");
            end

            done = 1'b1;
        end

        // The case runs one maintenance scan.
        initial begin
            #(100000 + SCAN_NS);
            if (!done) begin
                $fatal(1, "cache MMIO test timeout");
            end
        end
