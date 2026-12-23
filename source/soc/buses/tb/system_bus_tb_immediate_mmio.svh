// An independent router drives an immediate or stalled MMIO device. Its operation
// scoreboard checks that reset and adjacent requests preserve exactly-once completion.
// Run: make sim source/soc/buses/blocking.toml BENCH=system_bus_tb

        localparam logic [63:0] READ_SEED = 64'h0123_4567_89ab_cdef; // distinct bytes expose lane selection
        localparam int COMPLETION_LIMIT = 20; // CPU edges allowed per fixture access
        logic immediate_clk = 0;
        logic immediate_n_rst = 0;
        logic permit_ready = 1;
        logic target_error = 0;
        logic device_complete;
        int completions = 0;
        int writes = 0;
        int consuming_reads = 0;
        memory_port_if request();
        memory_port_if ram_target();
        memory_port_if rom_target();
        memory_port_if debug_host();
        mmio_if device();
        system_bus #(.ENABLE_MMIO(1)) router(immediate_clk, immediate_n_rst,
            request, ram_target, rom_target, debug_host, device);
        always #5 begin
            immediate_clk = !immediate_clk;
        end
        assign system_bus_tb.immediate_mmio.ram_target.complete = 1'b0;
        assign system_bus_tb.immediate_mmio.ram_target.error = 1'b0;
        assign system_bus_tb.immediate_mmio.ram_target.read_data = '0;
        assign system_bus_tb.immediate_mmio.rom_target.complete = 1'b0;
        assign system_bus_tb.immediate_mmio.rom_target.error = 1'b0;
        assign system_bus_tb.immediate_mmio.rom_target.read_data = '0;
        assign system_bus_tb.immediate_mmio.device.ready = permit_ready;
        assign system_bus_tb.immediate_mmio.device.error = target_error;
        assign device_complete = immediate_n_rst && system_bus_tb.immediate_mmio.device.valid &&
            system_bus_tb.immediate_mmio.device.ready;
        // Each successful consuming read changes the next response, exposing
        // either a repeated operation or sampling after the completion edge.
        assign system_bus_tb.immediate_mmio.device.read_data = READ_SEED + (64'(consuming_reads) << 32);

        always_ff @(posedge immediate_clk) begin
            if (device_complete) begin
                completions <= completions + 1;
                assert (system_bus_tb.immediate_mmio.device.address == TIMER_BASE && system_bus_tb.immediate_mmio.device.byte_enable == 8'hf0 &&
                    system_bus_tb.immediate_mmio.device.write_data[63:32] == READ_SEED[63:32])
                else begin
                    $fatal(1, "MMIO request fields changed");
                end
                if (!system_bus_tb.immediate_mmio.device.error) begin
                    if (system_bus_tb.immediate_mmio.device.write) begin
                        writes <= writes + 1;
                    end
                    else begin
                        consuming_reads <= consuming_reads + 1;
                    end
                end
            end
        end

        task automatic access(input bit writing, input bit bad, input int stalled_edges,
            input bit poison_response = 0);
            int before_completions;
            int before_writes;
            int before_reads;
            int edges;
            bit completed;
            bit accepted;
            before_completions = completions;
            before_writes = writes;
            before_reads = consuming_reads;
            edges = 0;
            completed = 0;
            system_bus_tb.immediate_mmio.request.operation = writing ? MEMORY_WRITE : MEMORY_READ;
            system_bus_tb.immediate_mmio.request.valid = 1'b1;
            target_error = bad;
            permit_ready = stalled_edges == 0;
            while (!completed && edges < COMPLETION_LIMIT) begin
                @(posedge immediate_clk);
                edges++;
                accepted = device_complete;
                if (system_bus_tb.immediate_mmio.request.complete) begin
                    assert (system_bus_tb.immediate_mmio.request.error == bad &&
                        edges == stalled_edges + 2)
                    else begin
                        $fatal(1, "MMIO response status/timing edges=%0d", edges);
                    end
                    if (!writing && !bad) begin
                        assert (system_bus_tb.immediate_mmio.request.read_data[63:32] ==
                            READ_SEED[63:32] + 32'(before_reads))
                        else begin
                            $fatal(1, "Consuming-read response was sampled after acceptance");
                        end
                    end
                    completed = 1;
                end
                #1;
                if (edges >= stalled_edges) begin
                    permit_ready = 1;
                end
                if (accepted && poison_response) begin
                    target_error = !bad;
                end
            end
            assert (completed && completions == before_completions + 1 &&
                writes == before_writes + int'(writing && !bad) &&
                consuming_reads == before_reads + int'(!writing && !bad))
            else begin
                $fatal(1, "MMIO accepted multiple times: completions=%0d expected=%0d writes=%0d reads=%0d",
                    completions, before_completions + 1, writes, consuming_reads);
            end
        endtask

        initial begin
            int before_reset;
            system_bus_tb.immediate_mmio.request.valid = 1'b0;
            system_bus_tb.immediate_mmio.request.operation = MEMORY_READ;
            system_bus_tb.immediate_mmio.request.address = TIMER_BASE;
            system_bus_tb.immediate_mmio.request.write_data = READ_SEED;
            system_bus_tb.immediate_mmio.request.byte_enable = 8'hf0;
            system_bus_tb.immediate_mmio.debug_host.valid = 1'b0;
            system_bus_tb.immediate_mmio.debug_host.operation = MEMORY_READ;
            system_bus_tb.immediate_mmio.debug_host.byte_enable = '0;
            system_bus_tb.immediate_mmio.debug_host.address = 0;
            system_bus_tb.immediate_mmio.debug_host.write_data = 0;
            repeat (2) begin
                @(negedge immediate_clk);
            end
            immediate_n_rst = 1;
            @(negedge immediate_clk);
            // Identical adjacent writes are separate operations.
            access(1, 0, 0);
            access(1, 0, 0);
            // Data/status changes after acceptance must leave the saved reply intact.
            access(0, 0, 0, 1);
            access(0, 0, 0, 1);
            access(1, 1, 0, 1);
            access(0, 1, 0, 1);
            // Delayed acceptance exercises routing selected before device completion.
            access(1, 0, 3, 1);
            access(0, 0, 2, 1);

            // Reset before device completion cancels the held command.
            before_reset = completions;
            permit_ready = 0;
            system_bus_tb.immediate_mmio.request.operation = MEMORY_WRITE;
            system_bus_tb.immediate_mmio.request.valid = 1'b1;
            repeat (2) begin
                @(negedge immediate_clk);
            end
            system_bus_tb.immediate_mmio.request.valid = 1'b0;
            immediate_n_rst = 0;
            #1;
            assert (!system_bus_tb.immediate_mmio.request.complete && !system_bus_tb.immediate_mmio.device.valid && completions == before_reset)
            else begin
                $fatal(1, "Reset before MMIO completion applied an operation");
            end
            repeat (2) begin
                @(negedge immediate_clk);
            end
            immediate_n_rst = 1;
            @(negedge immediate_clk);
            access(1, 0, 0);

            // A device operation completed before reset remains counted, while
            // its unconsumed router reply is discarded and cannot replay.
            before_reset = completions;
            system_bus_tb.immediate_mmio.request.operation = MEMORY_WRITE;
            system_bus_tb.immediate_mmio.request.valid = 1'b1;
            target_error = 0;
            @(posedge immediate_clk);
            #1;
            system_bus_tb.immediate_mmio.request.valid = 1'b0;
            immediate_n_rst = 0;
            #1;
            assert (completions == before_reset + 1 && !system_bus_tb.immediate_mmio.request.complete && !system_bus_tb.immediate_mmio.device.valid)
            else begin
                $fatal(1, "Reset after MMIO acceptance lost or repeated the operation");
            end
            repeat (2) begin
                @(negedge immediate_clk);
            end
            immediate_n_rst = 1;
            @(negedge immediate_clk);
            access(0, 0, 0, 1);
            system_bus_tb.immediate_mmio.request.valid = 1'b0;
            immediate_done = 1;
            $display("PASS: immediate/stalled MMIO, consuming reads, error capture and reset");
        end
