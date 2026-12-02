// Two decoder fixtures drive device hits and holes with external routing enabled or
// disabled. Check delayed responses, captured errors and exactly-once writes.
// Device 0 and the external target invert their read_data once valid falls, so
// the reply must carry the data captured at completion. The external target
// waits wait_edges like device 0, so a forwarded hole replies only after it.
// Device 1 spans 0x1104-0x110b, so each of its two beats has one half outside
// its extent: the enabled half alone decides between device 1 and the hole.
// Device 2 spans 0x1200-0x120b: the upper half of beat 0x1208 is a four-byte
// hole after the window and never reaches device 2.
// Device 3 spans 0x40000000-0xbfffffff. Seeded beats reach it and the holes above
// and below it with misaligned addresses, empty, partial, mixed and full masks, and
// up to 20 stalled edges. Each pair of beats uses a write and reply value, then its
// complement.
// Device 3 and the external target invert their response until they complete, so
// the reply must carry the values from the completion edge. Every forwarded
// request must match the host's fields on every edge, and no port may see a
// request, or the host a response, without a host request. Reset between clock
// edges must clear a response that the host has not yet consumed, and must not
// capture a request that it interrupts before the capture edge.
// Run: make sim source/soc/buses/mmio.toml BENCH=mmio_decode_bus_tb

        logic clk = 0;
        logic n_rst = 0;
        logic case_done = 0;
        mmio_if bus();
        mmio_if devices[4]();
        mmio_if external_bus();
        int writes = 0;
        int window_writes = 0;
        int external_writes = 0;
        int age = 0;
        int external_age = 0;
        int wide_age = 0;
        int wait_edges = 0;
        int wide_accepts = 0; // beats that device 3 completed
        int external_accepts = 0;
        logic [63:0] reply = 0; // device 3 and external read data at completion
        bit reply_error = 0;
        logic [63:0] random_state = 64'h9e3779b97f4a7c15;
        assign done[trial] = case_done;
        always #5 clk = !clk;
        assign cases[trial].bus.clk = clk;
        assign cases[trial].bus.n_rst = n_rst;
        mmio_decode_bus #(.NUM_DEVICES(4), .BASES({32'h40000000, 32'h1200, 32'h1104, 32'h1000}),
            .SIZES({32'h80000000, 32'd12, 32'd8, 32'd8}),
            .ENABLE_EXTERNAL(trial == 1)) DUT(bus, devices, external_bus);
        assign devices[0].ready = age >= wait_edges;
        assign devices[0].error = devices[0].byte_enable == 0;
        assign devices[0].read_data = {devices[0].address, devices[0].address ^ 32'h87654321} ^
            {64{!devices[0].valid}};
        assign devices[1].ready = 1;
        assign devices[1].error = devices[1].byte_enable == 0;
        assign devices[1].read_data = {devices[1].address ^ 32'h0f0f0f0f, devices[1].address};
        assign devices[2].ready = 1;
        assign devices[2].error = devices[2].byte_enable == 0;
        assign devices[2].read_data = {devices[2].address ^ 32'h33333333, devices[2].address};
        assign devices[3].ready = wide_age >= wait_edges;
        assign devices[3].error = reply_error ^ !(devices[3].valid && devices[3].ready);
        assign devices[3].read_data = reply ^ {64{!(devices[3].valid && devices[3].ready)}};
        assign cases[trial].external_bus.ready = external_age >= wait_edges;
        assign cases[trial].external_bus.error = reply_error ^
            !(cases[trial].external_bus.valid && cases[trial].external_bus.ready);
        assign cases[trial].external_bus.read_data = reply ^
            {64{!(cases[trial].external_bus.valid && cases[trial].external_bus.ready)}};

        // Each port receives the host's whole request unchanged, only while the host
        // presents it and before its reply.
        for (genvar port = 0; port < 4; port++) begin : forwarded
            always @(posedge clk) begin
                if (n_rst && devices[port].valid) begin
                    assert (cases[trial].bus.valid && !cases[trial].bus.ready &&
                        {devices[port].write, devices[port].address, devices[port].write_data, devices[port].byte_enable} ===
                        {cases[trial].bus.write, cases[trial].bus.address, cases[trial].bus.write_data, cases[trial].bus.byte_enable})
                    else begin
                        $fatal(1, "Device %0d request differs from the host's", port);
                    end
                end
            end
        end
        always @(posedge clk) begin
            if (n_rst && cases[trial].external_bus.valid) begin
                assert (cases[trial].bus.valid && !cases[trial].bus.ready &&
                    {cases[trial].external_bus.write, cases[trial].external_bus.address,
                    cases[trial].external_bus.write_data, cases[trial].external_bus.byte_enable} ===
                    {cases[trial].bus.write, cases[trial].bus.address, cases[trial].bus.write_data, cases[trial].bus.byte_enable})
                else begin
                    $fatal(1, "External request differs from the host's");
                end
            end
        end

        always @(posedge clk) begin
            if (!n_rst) begin
                writes = 0;
                window_writes = 0;
                external_writes = 0;
                age <= 0;
                external_age <= 0;
                wide_age <= 0;
                wide_accepts = 0;
                external_accepts = 0;
            end
            else begin
                if (devices[3].valid && devices[3].ready) begin
                    wide_accepts++;
                end
                if (cases[trial].external_bus.valid && cases[trial].external_bus.ready) begin
                    external_accepts++;
                end
                if (devices[3].valid && !devices[3].ready) begin
                    wide_age <= wide_age + 1;
                end
                else begin
                    wide_age <= 0;
                end
                if (devices[0].valid && devices[0].ready) begin
                    if (devices[0].write && !devices[0].error) begin
                        writes++;
                    end
                end
                if (devices[2].valid && devices[2].ready && devices[2].write) begin
                    window_writes++;
                end
                if (cases[trial].external_bus.valid && cases[trial].external_bus.ready && cases[trial].external_bus.write) begin
                    external_writes++;
                end
                if (devices[0].valid && !devices[0].ready) begin
                    age <= age + 1;
                end
                else begin
                    age <= 0;
                end
                if (cases[trial].external_bus.valid && !cases[trial].external_bus.ready) begin
                    external_age <= external_age + 1;
                end
                else begin
                    external_age <= 0;
                end
            end
        end

        function automatic logic [63:0] next_random();
            // Xorshift64 uses shifts 13, 7 and 17.
            random_state ^= random_state << 13;
            random_state ^= random_state >> 7;
            random_state ^= random_state << 17;
            return random_state;
        endfunction

        // expected is also the read data that device 3 or the external target returns.
        task automatic transfer(input logic [31:0] address, input bit writing,
            input logic [7:0] mask, input int delay_edges, input bit bad,
            input logic [63:0] expected, input logic [63:0] data = 64'h123456789abcdef0);
            int edges;
            cases[trial].bus.valid = 1;
            cases[trial].bus.address = address;
            cases[trial].bus.write = writing;
            cases[trial].bus.byte_enable = mask;
            cases[trial].bus.write_data = data;
            reply = expected;
            reply_error = bad;
            wait_edges = delay_edges;
            #1;
            assert (!cases[trial].bus.ready)
            else begin
                $fatal(1, "Decoder response before capture");
            end
            edges = 0;
            do begin
                @(posedge clk);
                edges++;
            end
            while (!cases[trial].bus.ready);
            assert (edges == delay_edges + 2 && cases[trial].bus.error == bad && (bad || cases[trial].bus.read_data == expected))
            else begin
                $fatal(1, "Decoder latency/data trial=%0d edges=%0d address=%h", trial, edges, address);
            end
            assert (!cases[trial].devices[0].valid && !cases[trial].devices[1].valid && !cases[trial].devices[2].valid &&
                !cases[trial].devices[3].valid && !cases[trial].external_bus.valid)
            else begin
                $fatal(1, "Device request repeats during reply");
            end
            #1;
        endtask

        initial begin
            logic [63:0] choice;
            logic [63:0] data;
            logic [63:0] value;
            logic [31:0] address;
            logic [7:0] mask;
            bit wide; // device 3, otherwise a hole
            bit failing;
            int wide_expected;
            int external_expected;
            int waits[5] = '{0, 1, 6, 9, 20};
            cases[trial].bus.valid = 0;
            cases[trial].bus.write = 0;
            cases[trial].bus.address = 0;
            cases[trial].bus.write_data = 64'h123456789abcdef0;
            cases[trial].bus.byte_enable = '1;
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1;
            transfer('h1000, 1, 'h0f, 0, 0, 64'h0000100087655321);
            transfer('h1000, 1, 'hf0, 3, 0, 64'h0000100087655321);
            transfer('h1000, 0, 'h0f, 0, 0, 64'h0000100087655321);
            transfer('h1000, 1, 0, 0, 1, 0);
            transfer('h2000, 1, 'h0f, 0, trial == 0, 64'hfedcba9876543210);
            // Trial 1's external target holds this read two edges; trial 0
            // rejects the hole on its first edge.
            transfer('h2000, 0, 'h0f, trial == 1 ? 2 : 0, trial == 0, 64'hfedcba9876543210);
            // The upper half of beat 0x1100 and the lower half of beat 0x1108
            // are device 1; the other halves of those beats are holes.
            transfer('h1100, 0, 'hf0, 0, 0, 64'h0f0f1e0f00001100);
            transfer('h1100, 0, 'h0f, 0, trial == 0, 64'hfedcba9876543210);
            transfer('h1108, 0, 'h0f, 0, 0, 64'h0f0f1e0700001108);
            transfer('h1108, 0, 'hf0, 0, trial == 0, 64'hfedcba9876543210);
            cases[trial].bus.valid = 0;
            @(negedge clk);
            assert (writes == 2 && external_writes == trial)
            else begin
                $fatal(1, "Device writes commit more than once: %0d/%0d", writes, external_writes);
            end
            // Both halves of beat 0x1200 and the lower half of beat 0x1208 are
            // device 2; the upper half of beat 0x1208 is the hole at 0x120c.
            transfer('h1200, 0, 'h0f, 0, 0, 64'h3333213300001200);
            transfer('h1200, 1, 'hf0, 0, 0, 64'h3333213300001200);
            transfer('h1208, 1, 'h0f, 0, 0, 64'h3333213b00001208);
            transfer('h1208, 0, 'hf0, 0, trial == 0, 64'hfedcba9876543210);
            transfer('h1208, 1, 'hf0, 0, trial == 0, 64'hfedcba9876543210);
            cases[trial].bus.valid = 0;
            @(negedge clk);
            assert (window_writes == 2 && external_writes == 2 * trial)
            else begin
                $fatal(1, "Hole after the 12-byte window reached device 2: %0d/%0d", window_writes, external_writes);
            end
            // Device 3 takes addresses whose top bits are 01 or 10. Holes take 11, or
            // 00 with bit 29 set, above every other window. Device 3 and trial 1's
            // external target each see both values of every address bit.
            wide_expected = wide_accepts;
            external_expected = external_accepts;
            for (int beat = 0; beat < 80; beat++) begin
                if (beat % 2 == 0) begin
                    data = next_random();
                    value = next_random();
                end
                else begin
                    data = ~data;
                    value = ~value;
                end
                choice = next_random();
                wide = beat % 4 < 2;
                address = choice[31:0];
                address[31:30] = wide ? (choice[32] ? 2'b10 : 2'b01) : {2{choice[32]}};
                if (!wide && !choice[32]) begin
                    address[29] = 1'b1;
                end
                failing = wide || trial == 1 ? choice[33] : 1'b1;
                mask = choice[42:35];
                // Beats alternate between the targets in pairs, so each target
                // receives an empty mask and then a full one.
                if (beat < 4) begin
                    mask = 8'h00;
                end
                else if (beat < 8) begin
                    mask = 8'hff;
                end
                transfer(address, choice[34], mask,
                    wide || trial == 1 ? waits[beat % 5] : 0, failing, value, data);
                if (wide) begin
                    wide_expected++;
                end
                else if (trial == 1) begin
                    external_expected++;
                end
            end
            // Idle fields that name device 0, then a hole, start no request.
            cases[trial].bus.valid = 0;
            cases[trial].bus.write = 1;
            cases[trial].bus.byte_enable = 'h0f;
            wait_edges = 0;
            for (int hole = 0; hole < 2; hole++) begin
                cases[trial].bus.address = hole == 0 ? 'h1000 : 'h2000;
                repeat (3) begin
                    @(posedge clk);
                    #1;
                    assert (!cases[trial].bus.ready)
                    else begin
                        $fatal(1, "Response without a request");
                    end
                end
            end
            assert (wide_accepts == wide_expected && external_accepts == external_expected)
            else begin
                $fatal(1, "Device 3 and the external target completed %0d/%0d beats, expected %0d/%0d",
                    wide_accepts, external_accepts, wide_expected, external_expected);
            end

            // The response is held from its capture edge until the host's next edge.
            // Seeing it first keeps an initial zero from standing in for reset.
            cases[trial].bus.address = 'h1000;
            cases[trial].bus.valid = 1;
            cases[trial].bus.write = 0;
            @(posedge clk);
            #1;
            assert (cases[trial].bus.ready)
            else begin
                $fatal(1, "No response is held for reset to clear");
            end
            cases[trial].bus.valid = 0;
            n_rst = 0;
            #1;
            assert (!cases[trial].bus.ready)
            else begin
                $fatal(1, "Reset between clock edges leaves the response valid");
            end
            @(negedge clk);
            n_rst = 1;

            // Device 0 is ready, so only the next clock edge may capture this request.
            // The host drops valid just after reset interrupts it.
            @(posedge clk);
            #1;
            cases[trial].bus.valid = 1;
            #1;
            n_rst = 0;
            #1;
            assert (!cases[trial].bus.ready)
            else begin
                $fatal(1, "Reset captures the request that it interrupts");
            end
            cases[trial].bus.valid = 0;
            @(negedge clk);
            n_rst = 1;
            transfer('h1000, 0, 'h0f, 0, 0, 64'h0000100087655321);
            cases[trial].bus.valid = 0;
            case_done = 1;
        end
