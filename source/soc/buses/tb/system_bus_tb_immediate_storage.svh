// An independent router drives RAM and ROM models whose completion delay the
// stimulus sets per beat; delay zero completes on the edge that first presents
// the command. An immediate MMIO device and rejected commands sit between them.
// Each access checks its completion edge, error and read data, exactly one
// completion at its own port, and exactly one access at its target, with one
// physical write per RAM write. Accesses run singly, back to back with identical
// fields, from the test port, and mixed with delayed targets.
// Run: make sim source/soc/buses/blocking.toml BENCH=system_bus_tb

        typedef enum logic [1:0] {TARGET_RAM, TARGET_ROM, TARGET_DEVICE, TARGET_NONE} storage_target_t;
        localparam int STORAGE_BEATS = 16; // RAM model window from the RAM base
        localparam logic [31:0] RAM_ERROR_OFFSET = 32'h78; // RAM model completes this beat with error
        localparam logic [63:0] DEVICE_DATA = 64'h0bad_cafe_0dd0_f00d; // distinct from storage and ROM beats
        localparam int COMPLETION_LIMIT = 8; // edges allowed per fixture access
        logic storage_clk = 0;
        logic storage_n_rst = 0;
        int ram_delay = 0; // edges between the capture edge and RAM completion
        int rom_delay = 0; // edges between the capture edge and ROM completion
        int ram_waited = 0; // edges the current RAM beat has waited
        int rom_waited = 0; // edges the current ROM beat has waited
        int ram_accesses = 0;
        int ram_writes = 0;
        int rom_accesses = 0;
        int device_accesses = 0;
        int fabric_completions = 0;
        int test_completions = 0;
        beat_t storage [STORAGE_BEATS];
        logic [3:0] ram_index;
        memory_port_if request();
        memory_port_if ram_target();
        memory_port_if rom_target();
        memory_port_if debug_host();
        mmio_if device();
        system_bus #(.ENABLE_MMIO(1)) router(storage_clk, storage_n_rst,
            request, ram_target, rom_target, debug_host, device);
        always #5 begin
            storage_clk = !storage_clk;
        end

        function automatic beat_t storage_seed(input int beat);
            return {32'h5eed_0000 | 32'(beat), 32'hc0de_0000 | 32'(beat)};
        endfunction

        function automatic beat_t rom_beat(input logic [31:0] offset);
            return {offset ^ 32'h1357_9bdf, offset};
        endfunction

        // Byte lanes of written data replace those of the previous beat.
        function automatic beat_t merge(input beat_t previous, input beat_t written, input byte_mask_t lanes);
            beat_t merged;
            for (int lane = 0; lane < 8; lane++) begin
                merged[8*lane +: 8] = lanes[lane] ? written[8*lane +: 8] : previous[8*lane +: 8];
            end
            return merged;
        endfunction

        assign ram_index = system_bus_tb.immediate_storage.ram_target.address[6:3];
        assign system_bus_tb.immediate_storage.ram_target.complete =
            system_bus_tb.immediate_storage.ram_target.valid && ram_waited == ram_delay;
        assign system_bus_tb.immediate_storage.ram_target.error =
            system_bus_tb.immediate_storage.ram_target.address == RAM_ERROR_OFFSET;
        assign system_bus_tb.immediate_storage.ram_target.read_data = storage[ram_index];
        assign system_bus_tb.immediate_storage.rom_target.complete =
            system_bus_tb.immediate_storage.rom_target.valid && rom_waited == rom_delay;
        assign system_bus_tb.immediate_storage.rom_target.error = 1'b0;
        assign system_bus_tb.immediate_storage.rom_target.read_data =
            rom_beat(system_bus_tb.immediate_storage.rom_target.address);
        assign system_bus_tb.immediate_storage.device.ready = 1'b1;
        assign system_bus_tb.immediate_storage.device.error = 1'b0;
        assign system_bus_tb.immediate_storage.device.read_data = DEVICE_DATA;

        // Every edge with valid && complete is one physical access. A RAM
        // write without error changes the enabled lanes of its beat.
        always_ff @(posedge storage_clk) begin
            if (!storage_n_rst) begin
                ram_waited <= 0;
                for (int beat = 0; beat < STORAGE_BEATS; beat++) begin
                    storage[beat] <= storage_seed(beat);
                end
            end
            else if (system_bus_tb.immediate_storage.ram_target.complete) begin
                assert (system_bus_tb.immediate_storage.ram_target.address < 32'(STORAGE_BEATS * 8))
                else begin
                    $fatal(1, "RAM port address %h outside the model window",
                        system_bus_tb.immediate_storage.ram_target.address);
                end
                ram_waited <= 0;
                ram_accesses <= ram_accesses + 1;
                if (system_bus_tb.immediate_storage.ram_target.operation == MEMORY_WRITE &&
                    !system_bus_tb.immediate_storage.ram_target.error) begin
                    ram_writes <= ram_writes + 1;
                    storage[ram_index] <= merge(storage[ram_index],
                        system_bus_tb.immediate_storage.ram_target.write_data,
                        system_bus_tb.immediate_storage.ram_target.byte_enable);
                end
            end
            else if (system_bus_tb.immediate_storage.ram_target.valid) begin
                ram_waited <= ram_waited + 1;
            end
        end

        always_ff @(posedge storage_clk) begin
            if (!storage_n_rst) begin
                rom_waited <= 0;
            end
            else if (system_bus_tb.immediate_storage.rom_target.complete) begin
                rom_waited <= 0;
                rom_accesses <= rom_accesses + 1;
            end
            else if (system_bus_tb.immediate_storage.rom_target.valid) begin
                rom_waited <= rom_waited + 1;
            end
        end

        always_ff @(posedge storage_clk) begin
            if (storage_n_rst && system_bus_tb.immediate_storage.device.valid) begin
                device_accesses <= device_accesses + 1;
            end
            if (system_bus_tb.immediate_storage.request.valid &&
                system_bus_tb.immediate_storage.request.complete) begin
                fabric_completions <= fabric_completions + 1;
            end
            if (system_bus_tb.immediate_storage.debug_host.valid &&
                system_bus_tb.immediate_storage.debug_host.complete) begin
                test_completions <= test_completions + 1;
            end
        end

        // Present one beat from just after a rising edge and hold it through
        // its completion edge. Completion is sampled at the falling edge before
        // each rising edge; edge 1 is the first edge that sees the command.
        // valid stays high, so the next call presents an adjacent beat.
        task automatic access(input bit from_test, input memory_operation_t operation,
            input logic [31:0] address, input byte_mask_t lanes, input beat_t data,
            input storage_target_t target, input int expected_edges, input bit bad,
            input beat_t expected);
            int edges;
            bit completed;
            bit sampled_error;
            beat_t sampled_data;
            int before_fabric;
            int before_test;
            int before_ram;
            int before_writes;
            int before_rom;
            int before_device;
            edges = 0;
            completed = 0;
            before_fabric = fabric_completions;
            before_test = test_completions;
            before_ram = ram_accesses;
            before_writes = ram_writes;
            before_rom = rom_accesses;
            before_device = device_accesses;
            if (from_test) begin
                system_bus_tb.immediate_storage.debug_host.operation = operation;
                system_bus_tb.immediate_storage.debug_host.address = address;
                system_bus_tb.immediate_storage.debug_host.byte_enable = lanes;
                system_bus_tb.immediate_storage.debug_host.write_data = data;
                system_bus_tb.immediate_storage.debug_host.valid = 1'b1;
            end
            else begin
                system_bus_tb.immediate_storage.request.operation = operation;
                system_bus_tb.immediate_storage.request.address = address;
                system_bus_tb.immediate_storage.request.byte_enable = lanes;
                system_bus_tb.immediate_storage.request.write_data = data;
                system_bus_tb.immediate_storage.request.valid = 1'b1;
            end
            while (!completed && edges < COMPLETION_LIMIT) begin
                @(negedge storage_clk);
                if (from_test) begin
                    completed = system_bus_tb.immediate_storage.debug_host.complete;
                    sampled_error = system_bus_tb.immediate_storage.debug_host.error;
                    sampled_data = system_bus_tb.immediate_storage.debug_host.read_data;
                end
                else begin
                    completed = system_bus_tb.immediate_storage.request.complete;
                    sampled_error = system_bus_tb.immediate_storage.request.error;
                    sampled_data = system_bus_tb.immediate_storage.request.read_data;
                end
                @(posedge storage_clk);
                edges++;
            end
            #1;
            assert (ram_writes == before_writes + int'(target == TARGET_RAM && operation == MEMORY_WRITE && !bad))
            else begin
                $fatal(1, "One write at %h made %0d physical RAM writes", address, ram_writes - before_writes);
            end
            assert (ram_accesses == before_ram + int'(target == TARGET_RAM) &&
                rom_accesses == before_rom + int'(target == TARGET_ROM) &&
                device_accesses == before_device + int'(target == TARGET_DEVICE))
            else begin
                $fatal(1, "Access at %h reached targets RAM=%0d ROM=%0d MMIO=%0d times",
                    address, ram_accesses - before_ram, rom_accesses - before_rom,
                    device_accesses - before_device);
            end
            assert (completed && edges == expected_edges)
            else begin
                $fatal(1, "Access at %h completed=%0d on edge %0d, expected edge %0d",
                    address, completed, edges, expected_edges);
            end
            assert (fabric_completions == before_fabric + int'(!from_test) &&
                test_completions == before_test + int'(from_test))
            else begin
                $fatal(1, "Access at %h completed fabric=%0d test=%0d times",
                    address, fabric_completions - before_fabric, test_completions - before_test);
            end
            assert (sampled_error == bad && (bad || operation == MEMORY_WRITE || sampled_data == expected))
            else begin
                $fatal(1, "Access at %h error=%0d data=%h, expected error=%0d data=%h",
                    address, sampled_error, sampled_data, bad, expected);
            end
        endtask

        initial begin
            beat_t first;
            beat_t second;
            int before_ram;
            int before_rom;
            int before_device;
            system_bus_tb.immediate_storage.request.valid = 1'b0;
            system_bus_tb.immediate_storage.request.operation = MEMORY_READ;
            system_bus_tb.immediate_storage.request.address = RAM_BASE;
            system_bus_tb.immediate_storage.request.byte_enable = '1;
            system_bus_tb.immediate_storage.request.write_data = '0;
            system_bus_tb.immediate_storage.debug_host.valid = 1'b0;
            system_bus_tb.immediate_storage.debug_host.operation = MEMORY_READ;
            system_bus_tb.immediate_storage.debug_host.address = RAM_BASE;
            system_bus_tb.immediate_storage.debug_host.byte_enable = '1;
            system_bus_tb.immediate_storage.debug_host.write_data = '0;
            repeat (2) begin
                @(negedge storage_clk);
            end
            storage_n_rst = 1;
            @(posedge storage_clk);
            #1;

            // Single immediate RAM write, then a read of the merged beat.
            first = merge(storage_seed(1), 64'h1111_2222_3333_4444, 8'h3c);
            access(0, MEMORY_WRITE, RAM_BASE + 32'h08, 8'h3c, 64'h1111_2222_3333_4444, TARGET_RAM, 1, 0, '0);
            system_bus_tb.immediate_storage.request.valid = 1'b0;
            @(posedge storage_clk);
            #1;
            access(0, MEMORY_READ, RAM_BASE + 32'h08, '1, '0, TARGET_RAM, 1, 0, first);
            system_bus_tb.immediate_storage.request.valid = 1'b0;
            @(posedge storage_clk);
            #1;

            // Adjacent immediate beats; identical writes are two operations.
            second = 64'h5555_6666_7777_8888;
            access(0, MEMORY_WRITE, RAM_BASE + 32'h10, '1, second, TARGET_RAM, 1, 0, '0);
            access(0, MEMORY_WRITE, RAM_BASE + 32'h10, '1, second, TARGET_RAM, 1, 0, '0);
            access(0, MEMORY_READ, RAM_BASE + 32'h10, '1, '0, TARGET_RAM, 1, 0, second);
            access(0, MEMORY_READ, RAM_BASE + 32'h10, '1, '0, TARGET_RAM, 1, 0, second);
            access(0, MEMORY_WRITE, RAM_BASE + 32'h08, 8'hc0, 64'h9900_0000_0000_0000, TARGET_RAM, 1, 0, '0);
            first = merge(first, 64'h9900_0000_0000_0000, 8'hc0);
            access(0, MEMORY_READ, RAM_BASE + 32'h08, '1, '0, TARGET_RAM, 1, 0, first);
            access(0, MEMORY_FETCH, RAM_BASE + 32'h18, '1, '0, TARGET_RAM, 1, 0, storage_seed(3));

            // An immediate RAM error completes once and writes nothing.
            access(0, MEMORY_READ, RAM_BASE + RAM_ERROR_OFFSET, '1, '0, TARGET_RAM, 1, 1, '0);
            access(0, MEMORY_WRITE, RAM_BASE + RAM_ERROR_OFFSET, '1, '1, TARGET_RAM, 1, 1, '0);

            // Immediate ROM fetches and reads, adjacent to RAM and each other.
            access(0, MEMORY_FETCH, BOOT_ROM_BASE + 32'h10, '1, '0, TARGET_ROM, 1, 0, rom_beat(32'h10));
            access(0, MEMORY_READ, BOOT_ROM_BASE + 32'h18, '1, '0, TARGET_ROM, 1, 0, rom_beat(32'h18));
            access(0, MEMORY_FETCH, BOOT_ROM_BASE + 32'h18, '1, '0, TARGET_ROM, 1, 0, rom_beat(32'h18));
            access(0, MEMORY_READ, RAM_BASE + 32'h10, '1, '0, TARGET_RAM, 1, 0, second);
            system_bus_tb.immediate_storage.request.valid = 1'b0;
            @(posedge storage_clk);
            #1;

            // Immediate targets beside delayed RAM/ROM, an MMIO device and
            // rejected commands, all adjacent.
            ram_delay = 0;
            rom_delay = 1;
            access(0, MEMORY_WRITE, RAM_BASE + 32'h20, '1, 64'h0123_4567_89ab_cdef, TARGET_RAM, 1, 0, '0);
            access(0, MEMORY_FETCH, BOOT_ROM_BASE + 32'h20, '1, '0, TARGET_ROM, 2, 0, rom_beat(32'h20));
            access(0, MEMORY_READ, RAM_BASE + 32'h20, '1, '0, TARGET_RAM, 1, 0, 64'h0123_4567_89ab_cdef);
            access(0, MEMORY_READ, TIMER_BASE, '1, '0, TARGET_DEVICE, 2, 0, DEVICE_DATA);
            access(0, MEMORY_WRITE, RAM_BASE + 32'h28, 8'h0f, 64'h0000_0000_aaaa_bbbb, TARGET_RAM, 1, 0, '0);
            access(0, MEMORY_WRITE, BOOT_ROM_BASE + 32'h20, '1, '1, TARGET_NONE, 2, 1, '0);
            access(0, MEMORY_READ, RAM_BASE + 32'h29, '1, '0, TARGET_NONE, 2, 1, '0);
            access(0, MEMORY_READ, RAM_BASE + 32'h28, '1, '0, TARGET_RAM, 1, 0,
                merge(storage_seed(5), 64'h0000_0000_aaaa_bbbb, 8'h0f));
            ram_delay = 2;
            rom_delay = 0;
            access(0, MEMORY_READ, RAM_BASE + 32'h20, '1, '0, TARGET_RAM, 3, 0, 64'h0123_4567_89ab_cdef);
            access(0, MEMORY_FETCH, BOOT_ROM_BASE + 32'h28, '1, '0, TARGET_ROM, 1, 0, rom_beat(32'h28));
            access(0, MEMORY_WRITE, RAM_BASE + 32'h30, '1, 64'hfeed_face_dead_beef, TARGET_RAM, 3, 0, '0);
            access(0, MEMORY_WRITE, TIMER_BASE, 8'hf0, '0, TARGET_DEVICE, 2, 0, '0);
            access(0, MEMORY_READ, BOOT_ROM_BASE + 32'h30, '1, '0, TARGET_ROM, 1, 0, rom_beat(32'h30));
            ram_delay = 0;
            access(0, MEMORY_READ, RAM_BASE + 32'h30, '1, '0, TARGET_RAM, 1, 0, 64'hfeed_face_dead_beef);
            system_bus_tb.immediate_storage.request.valid = 1'b0;
            @(posedge storage_clk);
            #1;

            // Immediate test-port accesses complete only at the test port.
            access(1, MEMORY_WRITE, RAM_BASE + 32'h38, 8'hf0, 64'h7777_6666_0000_0000, TARGET_RAM, 1, 0, '0);
            access(1, MEMORY_READ, RAM_BASE + 32'h38, '1, '0, TARGET_RAM, 1, 0,
                merge(storage_seed(7), 64'h7777_6666_0000_0000, 8'hf0));
            access(1, MEMORY_READ, BOOT_ROM_BASE + 32'h38, '1, '0, TARGET_ROM, 1, 0, rom_beat(32'h38));
            system_bus_tb.immediate_storage.debug_host.valid = 1'b0;
            @(posedge storage_clk);
            #1;

            // A waiting fabric fetch takes the router on the edge after an
            // immediate test write completes, and completes there itself.
            system_bus_tb.immediate_storage.request.operation = MEMORY_FETCH;
            system_bus_tb.immediate_storage.request.address = BOOT_ROM_BASE + 32'h08;
            system_bus_tb.immediate_storage.request.valid = 1'b1;
            access(1, MEMORY_WRITE, RAM_BASE + 32'h40, '1, 64'h4040_4040_4040_4040, TARGET_RAM, 1, 0, '0);
            system_bus_tb.immediate_storage.debug_host.valid = 1'b0;
            access(0, MEMORY_FETCH, BOOT_ROM_BASE + 32'h08, '1, '0, TARGET_ROM, 1, 0, rom_beat(32'h08));
            system_bus_tb.immediate_storage.request.valid = 1'b0;

            // Idle requesters leave every target untouched.
            before_ram = ram_accesses;
            before_rom = rom_accesses;
            before_device = device_accesses;
            repeat (3) begin
                @(posedge storage_clk);
            end
            #1;
            assert (ram_accesses == before_ram && rom_accesses == before_rom && device_accesses == before_device)
            else begin
                $fatal(1, "Target access after the last completion");
            end
            storage_done = 1;
            $display("PASS: same-edge RAM/ROM completion, adjacent beats, delayed and MMIO targets");
        end
