// A RAM host changes live requests after capture and pulses reset during transfers. Check
// captured payload, latency, whether whole-mask writes reach storage, and that no
// completion appears from reset assertion through the local reset's release. With
// LAT>1, a loader write on the edge after reset entry yields to a staged bus write.
// Run: make sim source/soc/memory/bram.toml BENCH=ram_tb CASE=default_capacity

        bit case_done = 0;
        assign done[1] = case_done;
        import riscv_pkg::*;
        import memory_bus_pkg::*;
        logic clk = 0;
        logic n_rst = 1;
        initial begin
            if (case_selected("transactions")) begin
                forever #5 begin
                    clk = !clk;
                end
            end
        end
        memory_port_if bus();
        logic [soc_config_pkg::RAM_DEBUG_ADDR_W-1:0] debug_address = '0;
        logic debug_write = 1'b0;
        word_t debug_payload = '0;
        ram #(.LAT(LAT), .MEM_INIT_FILE("")) DUT(
            .clk(clk), .n_rst(n_rst), .ramif(bus),
            .dbg_addr(debug_address), .dbg_write(debug_write), .dbg_data_in(debug_payload),
            .dbg_data_out());

        localparam int BEATS = soc_config_pkg::RAM_BYTES / BEAT_BYTES;
        localparam int BEAT_ADDR_W = BEATS > 1 ? $clog2(BEATS) : 1;

        task automatic transfer(input bit write_request,
            input word_t address,
            input beat_t data,
            input byte_mask_t mask = '1);
            int completion_edges;
            int expected_edges;
            transactions.bus.address = address;
            transactions.bus.write_data = data;
            transactions.bus.byte_enable = mask;
            transactions.bus.valid = 1'b1;
            transactions.bus.operation = write_request ? MEMORY_WRITE : MEMORY_READ;
            completion_edges = 0;
            do begin
                @(posedge clk);
                completion_edges++;
            end
            while (!transactions.bus.complete);

            // Include capture and response-consumption edges around the target's
            // registered RAM operation and optional wait cycles.
            expected_edges = write_request ? LAT + 2 : LAT + 1;
            assert (completion_edges == expected_edges)
                else begin
                    $fatal(1, "Unexpected %s latency: got %0d edges expected %0d LAT=%0d",
                write_request ? "write" : "read", completion_edges, expected_edges, LAT);
                end
            // At completion the physical write must already have committed, and
            // read data must belong to this transaction, including same-address ops.
            if (!write_request) begin
                assert (transactions.bus.read_data === data)
                    else begin
                        $fatal(1, "Read mismatch at %h expected=%h actual=%h LAT=%0d", address, data, transactions.bus.read_data, LAT);
                    end
            end
            #1;
            if (write_request) begin
                for (int lane = 0; lane < BEAT_BYTES; lane++) begin
                    if (mask[lane]) begin
                        assert (transactions.DUT.memory.storage[BEAT_ADDR_W'(address >> 3)][8*lane +: 8] === data[8*lane +: 8])
                            else begin
                                $fatal(1, "Write acknowledged before commit at %h byte=%0d LAT=%0d", address, lane, LAT);
                            end
                    end
                end
            end
        endtask

        int reset_trials = 0;
        realtime last_clock_edge = 0;

        always @(posedge clk) begin
            last_clock_edge = $realtime;
        end

        // The write pins must remain clocked even when the requester changes every
        // live field asynchronously.
        always @(transactions.DUT.write_address or transactions.DUT.write_payload or transactions.DUT.write_lanes) begin
            if ($realtime > 0) begin
                assert ($realtime == last_clock_edge)
                else begin
                    $fatal(1, "Write controls changed away from clk LAT=%0d", LAT);
                end
            end
        end

        // Set from a reset trial's assertion to its end, while valid stays low.
        // Sampled between edges, so a response that reappears after release
        // but before the local reset ends is seen.
        bit reset_watch = 1'b0;

        always @(negedge clk) begin
            assert (!(reset_watch && transactions.bus.complete))
            else begin
                $fatal(1, "Completion during or after reset with no request LAT=%0d", LAT);
            end
        end

        always @(posedge clk) begin
            #1;
            assert (!(reset_watch && transactions.bus.complete))
            else begin
                $fatal(1, "Completion during or after reset with no request LAT=%0d", LAT);
            end
        end

        function automatic beat_t initial_beat(input int index);
            // Descending seed bytes identify lanes; the byte-spaced multiplier
            // gives each beat a distinct value throughout the default RAM.
            return 64'h8877665544332211 ^ (64'h0102040810204080 * 64'(index));
        endfunction

        task automatic reset_trial(input int edge_index, input int phase,
            input int mask_index, input bit short_pulse);
            realtime offset;
            byte_mask_t mask;
            int target;
            beat_t old_value;
            beat_t expected;
            beat_t payload;
            // Offsets are ns from the falling edge; 5 ns reaches the next rising
            // edge, and 0.001 ns is the simulator's 1 ps precision.
            case (phase)
                0: begin
                    offset = 4.0;
                end

                1: begin
                    offset = 4.9;
                end

                2: begin
                    offset = 4.999;
                end

                3: begin
                    offset = 5.0;
                end

                4: begin
                    offset = 5.001;
                end

                5: begin
                    offset = 5.1;
                end

                6: begin
                    offset = 6.0;
                end

                7: begin
                    offset = 8.0;
                end

                default: begin
                    offset = 10.0;
                end
            endcase
            case (mask_index)
                0: begin
                    mask = 8'hff;
                end

                1: begin
                    mask = 8'h55;
                end

                2: begin
                    mask = 8'haa;
                end

                default: begin
                    mask = 8'h81;
                end
            endcase
            @(negedge clk);
            for (int index = 0; index < BEATS; index++) begin
                transactions.DUT.memory.storage[index] = initial_beat(index);
            end
            // The odd stride 127 spreads targets without repeating a beat here.
            target = (reset_trials * 127) % BEATS;
            old_value = initial_beat(target);
            payload = ~old_value;
            expected = old_value;
            for (int lane = 0; lane < BEAT_BYTES; lane++) begin
                if (mask[lane]) begin
                    expected[8*lane +: 8] = payload[8*lane +: 8];
                end
            end
            transactions.bus.address = 32'(target * BEAT_BYTES);
            transactions.bus.write_data = payload;
            transactions.bus.byte_enable = mask;
            transactions.bus.valid = 1'b1;
            transactions.bus.operation = MEMORY_WRITE;
            #(offset + edge_index * 10.0); // 10 ns per 100 MHz clock period
            n_rst = 0;
            transactions.bus.address = 32'(((target + 1) % BEATS) * BEAT_BYTES);
            transactions.bus.write_data = '0;
            transactions.bus.byte_enable = ~mask;
            transactions.bus.valid = 1'b1;
            transactions.bus.operation = MEMORY_READ;
            #1ps;
            assert (!transactions.bus.complete && transactions.bus.read_data == {transactions.DUT.BAD, transactions.DUT.BAD})
            else begin
                $fatal(1, "Reset response gating LAT=%0d", LAT);
            end
            transactions.bus.valid = 1'b0;
            reset_watch = 1'b1;
            if (short_pulse) begin
                #199ps;
                n_rst = 1;
            end
            repeat (4) begin
                @(negedge clk);
            end
            n_rst = 1;
            repeat (4) begin
                @(negedge clk);
            end
            assert (transactions.DUT.memory.storage[target] === old_value || transactions.DUT.memory.storage[target] === expected)
            else begin
                $fatal(1, "Split write target=%0d edge=%0d phase=%0d mask=%h LAT=%0d", target, edge_index, phase, mask, LAT);
            end
            for (int index = 0; index < BEATS; index++) begin
                if (index != target) begin
                    assert (transactions.DUT.memory.storage[index] === initial_beat(index))
                    else begin
                        $fatal(1, "Misdirected write index=%0d target=%0d edge=%0d phase=%0d LAT=%0d", index, target, edge_index, phase, LAT);
                    end
                end
            end
            assert (!transactions.bus.complete)
            else begin
                $fatal(1, "Stale response after reset LAT=%0d", LAT);
            end
            reset_watch = 1'b0;
            reset_trials++;
        endtask

        // Reset asserts just before the edge that stages a captured write, so
        // requesters already hold valid low. A loader writes another beat on
        // the next edge, the one the staged write owns. The staged mask must
        // reach storage. With LAT=1 staging is the capture edge, which needs a
        // request during reset, so LAT=1 has no legal collision.
        task automatic loader_collision_trial(input int seed, input byte_mask_t mask);
            int target;
            int loader_beat;
            beat_t old_value;
            beat_t expected;
            beat_t payload;
            @(negedge clk);
            for (int index = 0; index < BEATS; index++) begin
                transactions.DUT.memory.storage[index] = initial_beat(index);
            end
            target = (seed * 127 + 3) % BEATS;
            loader_beat = (target + BEATS / 2) % BEATS;
            old_value = initial_beat(target);
            payload = ~old_value;
            expected = old_value;
            for (int lane = 0; lane < BEAT_BYTES; lane++) begin
                if (mask[lane]) begin
                    expected[8*lane +: 8] = payload[8*lane +: 8];
                end
            end
            transactions.bus.address = 32'(target * BEAT_BYTES);
            transactions.bus.write_data = payload;
            transactions.bus.byte_enable = mask;
            transactions.bus.valid = 1'b1;
            transactions.bus.operation = MEMORY_WRITE;
            do begin
                @(negedge clk);
            end
            while (!transactions.DUT.stage_write);
            #4;
            n_rst = 0;
            transactions.bus.valid = 1'b0;
            reset_watch = 1'b1;
            @(posedge clk);
            #1;
            assert (transactions.DUT.write_lanes == mask)
            else begin
                $fatal(1, "Fixture missed the staging edge LAT=%0d", LAT);
            end
            debug_address = soc_config_pkg::RAM_DEBUG_ADDR_W'(2 * loader_beat + seed % 2);
            debug_payload = 32'h5a3cc3a5 ^ word_t'(seed);
            debug_write = 1'b1;
            @(posedge clk);
            #1;
            debug_write = 1'b0;
            repeat (4) begin
                @(negedge clk);
            end
            n_rst = 1;
            repeat (4) begin
                @(negedge clk);
            end
            assert (transactions.DUT.memory.storage[target] === expected)
            else begin
                $fatal(1, "Loader write displaced the staged write target=%0d mask=%h LAT=%0d", target, mask, LAT);
            end
            for (int index = 0; index < BEATS; index++) begin
                if (index != target && index != loader_beat) begin
                    assert (transactions.DUT.memory.storage[index] === initial_beat(index))
                    else begin
                        $fatal(1, "Misdirected write index=%0d target=%0d LAT=%0d", index, target, LAT);
                    end
                end
            end
            reset_watch = 1'b0;
        endtask

        initial begin : stimulus
            if (!case_selected("transactions")) begin
                case_done = 1;
                disable stimulus;
            end
            transactions.bus.valid = 1'b0;
            transactions.bus.operation = MEMORY_READ;
            transactions.bus.address = 0;
            transactions.bus.write_data = 0;
            transactions.bus.byte_enable = '1;
            transactions.DUT.memory.storage[128] = 0;
            transactions.DUT.memory.storage[129] = 64'h9999999999999999;
            #1 n_rst = 0;
            repeat (3) begin
                @(negedge clk);
            end

            n_rst = 1;
            repeat (4) begin
                @(posedge clk);
            end
            #1;

            // Once the command is captured, changing the live address, data,
            // mask and operation cannot alter the pending physical RAM access.
            // All four change here to isolate the captured command.
            transactions.bus.address = 'h400;
            transactions.bus.write_data = 64'hffffffff12345678;
            transactions.bus.byte_enable = 8'h0f;
            transactions.bus.valid = 1'b1;
            transactions.bus.operation = MEMORY_WRITE;
            @(posedge clk);
            #1;
            assert (!transactions.bus.complete)
                else begin
                    $fatal(1, "Write command not captured");
                end
            transactions.bus.address = 'h408;
            transactions.bus.write_data = 0;
            transactions.bus.byte_enable = 8'hf0;
            transactions.bus.valid = 1'b1;
            transactions.bus.operation = MEMORY_READ;
            do @(posedge clk);
            while (!transactions.bus.complete);
            assert (transactions.bus.complete && !transactions.bus.error)
                else begin
                    $fatal(1, "Captured write response missing");
                end
            #1;
            assert (transactions.DUT.memory.storage[128] === 64'h0000000012345678 &&
                transactions.DUT.memory.storage[129] === 64'h9999999999999999)
                else begin
                    $fatal(1, "Live payload changed the captured write command");
                end
            transactions.bus.valid = 1'b0;
            repeat (3) begin
                @(posedge clk);
            end

            #1;
            transactions.bus.address = 'h400;
            transactions.bus.valid = 1'b1;
            transactions.bus.operation = MEMORY_READ;
            @(posedge clk);
            #1;
            assert (transactions.bus.complete == (LAT == 1))
                else begin
                    $fatal(1, "Read command not captured/executed");
                end
            transactions.bus.address = 'h408;
            transactions.bus.valid = 1'b0;
            do @(posedge clk);
            while (!transactions.bus.complete);
            assert (transactions.bus.complete && !transactions.bus.error)
                else begin
                    $fatal(1, "Captured read response missing");
                end
            assert (transactions.DUT.q === 64'h0000000012345678)
                else begin
                    $fatal(1, "Live address changed the captured read command");
                end
            #1;
            repeat (3) begin
                @(posedge clk);
            end

            #1;

            // Replace a completed write with a different-address read and zero live
            // write data; the previous write must retain its captured payload.
            transfer(1, 'h400, 64'h1122334455667788);
            transfer(0, 'h408, 64'h9999999999999999);
            assert (transactions.DUT.memory.storage[128] === 64'h1122334455667788)
                else begin
                    $fatal(1, "Stale write enable corrupted the previous write");
                end
            transfer(0, 'h400, 64'h1122334455667788);

            // Same address and same operation, no idle gap; only data changes.
            transfer(1, 'h400, 64'haabbccddeeff0011);
            transfer(1, 'h400, 64'hdeadbeefcafef00d);
            transfer(0, 'h400, 64'hdeadbeefcafef00d);
            transfer(1, 'h400, 64'hdeadbeefcafef00d);
            transfer(0, 'h400, 64'hdeadbeefcafef00d);
            transfer(0, 'h400, 64'hdeadbeefcafef00d);

            // Back-to-back partial writes must preserve disabled byte lanes.
            transfer(1, 'h400, 64'h0000000012345678, 8'h0f);
            transfer(1, 'h400, 64'h8765432100000000, 8'hf0);
            transfer(0, 'h400, 64'h8765432112345678);
            transfer(1, 'h408, 64'h123456789abcdef0);
            // Drop valid and change all payload wires after completion.
            transactions.bus.valid = 1'b0;
            transactions.bus.operation = MEMORY_READ;
            transactions.bus.address = 'h400;
            transactions.bus.write_data = 0;
            transactions.bus.byte_enable = '1;
            repeat (4) begin
                @(posedge clk);
            end

            #1;
            assert (transactions.DUT.memory.storage[128] === 64'h8765432112345678 &&
                transactions.DUT.memory.storage[129] === 64'h123456789abcdef0)
                else begin
                    $fatal(1, "Write after idle/request replacement corrupted RAM");
                end

            // Each edge index starts at capture (0) and ends at execution (LAT).
            // Offsets cover both sides of an edge, its exact simulation time and
            // the intervening half cycle. Masks exercise full, alternating and
            // endpoint lanes.
            for (int edge_index = 0; edge_index <= LAT; edge_index++) begin
                for (int phase = 0; phase < 9; phase++) begin
                    for (int mask_index = 0; mask_index < 4; mask_index++) begin
                        reset_trial(edge_index, phase, mask_index, 0);
                    end
                end
            end
            // A 200 ps reset pulse between edges must also discard the response
            // and propagate through the local reset before another request starts.
            // Phase 7 places the pulse 3 ns after each edge from capture to execution.
            for (int edge_index = 0; edge_index <= LAT; edge_index++) begin
                reset_trial(edge_index, 7, 0, 1);
            end
            if (LAT > 1) begin
                loader_collision_trial(0, 8'hff);
                loader_collision_trial(1, 8'h5a);
            end
            transfer(1, 'h400, 64'h1122334455667788);
            transfer(0, 'h400, 64'h1122334455667788);
            $display("PASS: capture-edge reads/latency, clocked writes, same-address accesses, masks and reset sweep LAT=%0d trials=%0d", LAT, reset_trials);
            case_done = 1;
        end
        initial begin : timeout
            if (!case_selected("transactions")) begin
                disable timeout;
            end
            #1000000;
            if (!case_done) begin
                $fatal(1, "RAM transaction timeout LAT=%0d", LAT);
            end
        end
