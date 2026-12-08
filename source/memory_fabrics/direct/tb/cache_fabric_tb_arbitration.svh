// Drive held tile requests against a scripted registered target reply with no
// masters connected. Check idle data priority, fetch ownership under competing
// data, every command field through completion, adjacent beats, errors, reset
// cancellation and the zeroed coherence sideband. A zero-wait target that
// completes on every valid edge checks that a data write, successful or
// failing, reaches the target once and completes once for the tile.
// Run: make sim source/memory_fabrics/direct/fabric.toml BENCH=cache_fabric_tb

        assign coherent.request = COHERENT_NONE;
        assign coherent.snoop_response = SNOOP_MISS;
        assign coherent.snoop_line = '0;
        assign coherent.lock = 1'b0;
        assign coherent.lock_address = '0;

        // Without masters the fabric presents a private tile's sideband.
        always @(negedge clk) begin
            assert (!coherent.shared && !coherent.upgrade_wait && !coherent.lock_wait &&
                coherent.snoop_command == SNOOP_NONE && coherent.snoop_address == 0 && m_ready == 0)
            else begin
                $fatal(1, "Fabric without masters drives the coherence sideband");
            end
        end

        int target_writes = 0; // rising edges that complete a write at the target
        int tile_data_completions = 0; // rising edges that complete a data beat for the tile
        logic last_data_error = 1'b0; // data_error at the latest tile data completion

        // Active-region sampling at the edge sees the values the edge acts on.
        always @(posedge clk) begin
            if (n_rst && ramif.valid && ramif.complete && ramif.operation == MEMORY_WRITE) begin
                target_writes++;
            end
            if (n_rst && (bus.data_read || bus.data_write) && !bus.data_wait) begin
                tile_data_completions++;
                last_data_error = bus.data_error;
            end
        end

        // The target completes every edge with valid high, starting with the
        // first. The tile holds the write until it observes completion and then
        // removes it, as cache_fabric_if.vh requires.
        task automatic zero_wait_write(input bit error_reply);
            int writes_before;
            int completions_before;
            @(negedge clk);
            writes_before = target_writes;
            completions_before = tile_data_completions;
            ramif.complete = 1'b1;
            ramif.error = error_reply;
            bus.data_write = 1'b1;
            for (int edge_count = 0; edge_count < 3 && tile_data_completions == completions_before; edge_count++) begin
                @(posedge clk);
                #1;
            end
            bus.data_write = 1'b0;
            repeat (2) begin
                @(posedge clk);
            end
            #1;
            assert (target_writes == writes_before + 1 && tile_data_completions == completions_before + 1 &&
                last_data_error == error_reply && !ramif.valid)
            else begin
                $fatal(1, "Zero-wait write error=%0b: target writes %0d, tile completions %0d, error %b",
                    error_reply, target_writes - writes_before, tile_data_completions - completions_before,
                    last_data_error);
            end
            ramif.complete = 1'b0;
            ramif.error = 1'b0;
        endtask

        task automatic command(input bit data_owner);
            #1;
            assert (ramif.valid == (data_owner ? bus.data_read || bus.data_write : bus.instruction_read))
            else begin
                $fatal(1, "Read enable");
            end
            assert (ramif.address == (data_owner ? bus.data_address : bus.instruction_address) &&
                ramif.write_data == (data_owner ? bus.data_write_data : 64'b0) &&
                ramif.byte_enable == (data_owner ? bus.data_mask : 8'hff) &&
                ramif.operation == (data_owner ?
                    (bus.data_write ? MEMORY_WRITE : MEMORY_READ) : MEMORY_FETCH))
            else begin
                $fatal(1, "Selected command changes while waiting");
            end
        endtask

        task automatic finish_beat(input bit data_owner, input bit error_reply);
            @(negedge clk);
            ramif.complete = 1'b1;
            ramif.error = error_reply;
            #1;
            assert (bus.data_wait == !data_owner && bus.instruction_wait == data_owner &&
                bus.data_error == (data_owner && error_reply) &&
                bus.instruction_error == (!data_owner && error_reply) &&
                bus.data_read_data == ramif.read_data && bus.instruction_data == ramif.read_data)
            else begin
                $fatal(1, "Completion ownership or payload");
            end
            @(posedge clk);
            #1;
            ramif.complete = 1'b0;
            ramif.error = 1'b0;
        endtask

        initial begin
            bus.instruction_read = 0;
            bus.instruction_address = 32'h100;
            bus.data_read = 0;
            bus.data_write = 0;
            bus.data_address = 32'h208;
            bus.data_write_data = 64'h0123456789abcdef;
            bus.data_mask = 8'h30;
            ramif.complete = 1'b0;
            ramif.error = 1'b0;
            ramif.read_data = 64'h8877665544332211;
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1;
            bus.instruction_read = 1;
            command(0);
            @(posedge clk);
            #1;
            ramif.complete = 1'b0;
            ramif.error = 1'b0;
            @(negedge clk);
            bus.data_write = 1;
            repeat (3) begin
                command(0);
                @(posedge clk);
                @(negedge clk);
                bus.data_write_data = ~bus.data_write_data;
            end
            finish_beat(0, 0);
            bus.instruction_read = 0;
            bus.instruction_address = 32'h300;
            command(1);
            @(posedge clk);
            #1;
            ramif.complete = 1'b0;
            ramif.error = 1'b0;
            @(negedge clk);
            bus.instruction_read = 1;
            command(1);
            finish_beat(1, 0);
            // Idle arbitration gives the adjacent data read priority over fetch.
            bus.data_write = 0;
            bus.data_read = 1;
            command(1);
            @(posedge clk);
            finish_beat(1, 1);
            bus.data_read = 0;
            command(0);
            @(posedge clk);
            finish_beat(0, 1);
            bus.instruction_read = 0;
            @(negedge clk);
            bus.data_read = 1;
            @(posedge clk);
            @(negedge clk);
            n_rst = 0;
            bus.data_read = 0;
            #1;
            assert (!ramif.valid && bus.data_wait && bus.instruction_wait &&
                !bus.data_error && !bus.instruction_error)
            else begin
                $fatal(1, "Reset gating");
            end
            bus.data_read = 0;
            @(negedge clk);
            n_rst = 1;
            bus.instruction_read = 1;
            command(0);
            @(posedge clk);
            finish_beat(0, 0);
            bus.instruction_read = 0;
            zero_wait_write(1'b0);
            zero_wait_write(1'b1);
            $display("PASS cache_fabric case=arbitration");
            done = 1'b1;
        end

        initial begin
            #2000;
            if (!done) begin
                $fatal(1, "Direct fabric timeout");
            end
        end
