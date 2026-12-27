// Tile and master drivers contend for a shared atomic bus. A memory model and transaction
// scoreboard check routing, snoop ordering and beat completion under stalls and faults.
// Run: make sim source/memory_fabrics/atomic_snoop/fabric.toml BENCH=atomic_snoop_bus_tb

        localparam int SLOT = environment_index % 24;
        localparam int NUM_TILES = 1 + (SLOT % 6) / 2;
        localparam int NUM_MASTERS = environment_index < 24 ? 0 : 1 + SLOT % 2;
        localparam int MASTER_PORTS = NUM_MASTERS > 0 ? NUM_MASTERS : 1;
        localparam int REQUESTERS = NUM_TILES + NUM_MASTERS;
        localparam bit CLEAN_LINE_SOURCE = 1'(SLOT % 2);
        localparam bit REGISTERED_REQUEST = 1'((SLOT / 6) % 2);
        localparam bit REGISTERED_RESPONSE = 1'(SLOT / 12);
        bit done = 0;
        assign environments_done[environment_index] = done;
        import coherence_pkg::*;
        import memory_bus_pkg::*;
        import atomic_snoop_uarch_pkg::*;

        logic clk = 1'b0;
        logic n_rst = 1'b0;
        always #5 begin
            clk = !clk;
        end

        cache_fabric_if cache_bus[NUM_TILES]();
        coherent_bus_if coherent[NUM_TILES]();
        memory_port_if ramif();
        mmio_if masters[MASTER_PORTS]();
        atomic_snoop_bus #(.NUM_TILES(NUM_TILES), .NUM_MASTERS(NUM_MASTERS), .CLEAN_LINE_SOURCE(clean_line_source_t'(CLEAN_LINE_SOURCE)),
            .REGISTERED_REQUEST(REGISTERED_REQUEST), .REGISTERED_RESPONSE(REGISTERED_RESPONSE))
            dut(clk, n_rst, cache_bus, coherent, masters, ramif);

        // Values deliberately differ by tile so supplier priority is observable.
        function automatic beat_t holder_beat(input int tile,
            input int high);
            return 64'ha500_0000_5a00_0000 | (64'(tile) << 32) | 64'(high);
        endfunction

        bus_request_t [REQUESTERS-1:0] request;
        logic [REQUESTERS-1:0][31:0] address;
        beat_t [REQUESTERS-1:0] write_data;
        byte_mask_t [REQUESTERS-1:0] mask;
        logic [REQUESTERS-1:0] fetch;
        logic [REQUESTERS-1:0][31:0] fetch_address;
        snoop_response_t [NUM_TILES-1:0] holder;
        logic [NUM_TILES-1:0][31:0] pending_cycles;
        int lookup_age[NUM_TILES];
        logic request_wait[REQUESTERS];
        logic request_error[REQUESTERS];
        beat_t read_data[REQUESTERS];
        logic shared[NUM_TILES];
        snoop_command_t command[NUM_TILES];
        logic [31:0] snoop_address[NUM_TILES];
        snoop_response_t response[NUM_TILES];
        logic fetch_wait[REQUESTERS];
        logic fetch_error[REQUESTERS];
        beat_t fetch_data[REQUESTERS];

        for (genvar tile = 0; tile < NUM_TILES; tile++) begin : ports
            // Drive after falling-edge stimulus so requests settle before sampling.
            always @(negedge clk) begin
                #1;
                case (request[tile])
                    BUS_READ: begin
                        environments[environment_index].coherent[tile].request = COHERENT_READ;
                    end

                    BUS_READ_EXCLUSIVE: begin
                        environments[environment_index].coherent[tile].request = COHERENT_READ_EXCLUSIVE;
                    end

                    BUS_WRITEBACK: begin
                        environments[environment_index].coherent[tile].request = COHERENT_WRITEBACK;
                    end

                    BUS_UPGRADE: begin
                        environments[environment_index].coherent[tile].request = COHERENT_UPGRADE;
                    end

                    default: begin
                        environments[environment_index].coherent[tile].request = COHERENT_NONE;
                    end
                endcase
                environments[environment_index].cache_bus[tile].data_read = request[tile] inside
                    {BUS_READ, BUS_READ_EXCLUSIVE, BUS_UNCACHED_READ, BUS_SNOOPED_READ};
                environments[environment_index].cache_bus[tile].data_write = request[tile] inside
                    {BUS_WRITEBACK, BUS_UNCACHED_WRITE, BUS_SNOOPED_WRITE};
                environments[environment_index].cache_bus[tile].data_address = address[tile];
                environments[environment_index].cache_bus[tile].data_write_data = write_data[tile];
                environments[environment_index].cache_bus[tile].data_mask = mask[tile];
                environments[environment_index].cache_bus[tile].instruction_read = fetch[tile];
                environments[environment_index].cache_bus[tile].instruction_address = fetch_address[tile];
            end
            assign response[tile] = environments[environment_index].coherent[tile].snoop_response;
            assign environments[environment_index].coherent[tile].snoop_line = {holder_beat(tile, 1), holder_beat(tile, 0)};
            assign environments[environment_index].coherent[tile].lock = 1'b0;
            assign environments[environment_index].coherent[tile].lock_address = '0;
            always @(negedge clk) begin
                #2;
                environments[environment_index].coherent[tile].snoop_response = lookup_age[tile] >= pending_cycles[tile] ? holder[tile] : SNOOP_PENDING;
            end
            assign request_wait[tile] = request[tile] == BUS_UPGRADE
                ? environments[environment_index].coherent[tile].upgrade_wait
                : environments[environment_index].cache_bus[tile].data_wait;
            assign request_error[tile] = environments[environment_index].cache_bus[tile].data_error;
            assign read_data[tile] = environments[environment_index].cache_bus[tile].data_read_data;
            assign shared[tile] = environments[environment_index].coherent[tile].shared;
            assign command[tile] = environments[environment_index].coherent[tile].snoop_command;
            assign snoop_address[tile] = environments[environment_index].coherent[tile].snoop_address;
            assign fetch_wait[tile] = environments[environment_index].cache_bus[tile].instruction_wait;
            assign fetch_error[tile] = environments[environment_index].cache_bus[tile].instruction_error;
            assign fetch_data[tile] = environments[environment_index].cache_bus[tile].instruction_data;

            always @(posedge clk) begin
                if (!n_rst || !(command[tile] inside {SNOOP_READ, SNOOP_INVALIDATE})) begin
                    lookup_age[tile] <= 0;
                end
                else begin
                    lookup_age[tile] <= lookup_age[tile] + 1;
                end
            end
        end

        for (genvar master = 0; master < MASTER_PORTS; master++) begin : master_ports
            assign environments[environment_index].masters[master].clk = clk;
            assign environments[environment_index].masters[master].n_rst = n_rst;
            if (master < NUM_MASTERS) begin : connected
                localparam int REQUESTER = NUM_TILES + master;
                always @(negedge clk) begin
                    #1;
                    environments[environment_index].masters[master].valid = request[REQUESTER] != BUS_IDLE;
                    environments[environment_index].masters[master].write = request[REQUESTER] inside {BUS_UNCACHED_WRITE, BUS_SNOOPED_WRITE};
                    environments[environment_index].masters[master].address = address[REQUESTER];
                    environments[environment_index].masters[master].byte_enable = mask[REQUESTER];
                    environments[environment_index].masters[master].write_data = write_data[REQUESTER];
                end
                assign request_wait[REQUESTER] = !environments[environment_index].masters[master].ready;
                assign request_error[REQUESTER] = environments[environment_index].masters[master].error;
                assign read_data[REQUESTER] = environments[environment_index].masters[master].read_data;
                assign fetch_wait[REQUESTER] = 1;
                assign fetch_error[REQUESTER] = 0;
                assign fetch_data[REQUESTER] = 0;
            end
            else begin : unused
                assign environments[environment_index].masters[master].valid = 0;
                assign environments[environment_index].masters[master].write = 0;
                assign environments[environment_index].masters[master].address = 0;
                assign environments[environment_index].masters[master].byte_enable = 0;
                assign environments[environment_index].masters[master].write_data = 0;
            end
        end

        // The reference states are independent of the DUT enum and next_state.
        typedef enum int {
            R_IDLE,
            R_FETCH,
            R_UNCACHED,
            R_WB_LOW,
            R_WB_HIGH,
            R_SNOOP,
            R_READ_LOW,
            R_READ_HIGH,
            R_FLUSH_LOW,
            R_FLUSH_HIGH,
            R_TRANSFER_LOW,
            R_TRANSFER_HIGH,
            R_DRAIN_LOW,
            R_DRAIN_HIGH,
            R_LOCK,
            R_SETTLE
        } reference_state_t;
        reference_state_t expected_state;
        beat_t memory[logic [31:3]];
        int latency = 0;
        int memory_age = 0;
        int error_state = -1;
        int memory_reads = 0;
        int memory_writes = 0;
        int memory_errors = 0;
        int completions = 0;
        int transactions = 0;
        int failure_notices = 0;
        int snoop_stalls = 0;
        int transaction_kind[10];
        int state_visits[16];
        string trial;

        function automatic beat_t memory_at(input logic [31:0] a);
            if (memory.exists(a[31:3])) begin
                return memory[a[31:3]];
            end
            return {a ^ 32'h0123_4567, a ^ 32'h89ab_cdef};
        endfunction

        always_comb begin
            environments[environment_index].ramif.read_data = memory_at(environments[environment_index].ramif.address);
        end
        assign environments[environment_index].ramif.complete = environments[environment_index].ramif.valid &&
            memory_age >= latency;
        assign environments[environment_index].ramif.error = environments[environment_index].ramif.complete &&
            int'(environments[environment_index].dut.state) == error_state;

        always @(posedge clk) begin
            if (!n_rst || !environments[environment_index].ramif.valid || environments[environment_index].ramif.complete) begin
                memory_age <= 0;
            end
            else begin
                memory_age <= memory_age + 1;
            end

            if (n_rst && environments[environment_index].ramif.complete) begin
                if ((environments[environment_index].ramif.valid && environments[environment_index].ramif.operation != MEMORY_WRITE)) begin
                    memory_reads++;
                end
                if ((environments[environment_index].ramif.valid && environments[environment_index].ramif.operation == MEMORY_WRITE)) begin
                    memory_writes++;
                end
                if (environments[environment_index].ramif.error) begin
                    memory_errors++;
                end
                else if ((environments[environment_index].ramif.valid && environments[environment_index].ramif.operation == MEMORY_WRITE)) begin
                    beat_t merged;
                    merged = memory_at(environments[environment_index].ramif.address);
                    for (int lane = 0; lane < 8; lane++) begin
                        if (environments[environment_index].ramif.byte_enable[lane]) begin
                            merged[8*lane +: 8] = environments[environment_index].ramif.write_data[8*lane +: 8];
                        end
                    end
                    memory[environments[environment_index].ramif.address[31:3]] = merged;
                end
            end
        end

        typedef struct packed {
            int owner;
            bus_request_t operation;
            bit instruction;
            int failing_state;
            int wait_cycles;
            logic [31:0] address;
            beat_t data;
            byte_mask_t mask;
            logic [31:0] fetch_address;
            snoop_response_t [NUM_TILES-1:0] holders;
            logic [NUM_TILES-1:0][31:0] delays;
        } transaction_t;
        transaction_t trials[$];
        string labels[$];

        // Queue immutable stimulus so all trials share one timed reference FSM.
        task automatic enqueue(input int owner,
            input bus_request_t operation,
            input bit instruction,
            input int failing_state = -1);
            transaction_t item;
            item.owner = owner;
            item.operation = operation;
            if (memory_map_pkg::is_cacheable(address[owner])) begin
                if (operation == BUS_UNCACHED_READ) begin
                    item.operation = BUS_SNOOPED_READ;
                end
                else if (operation == BUS_UNCACHED_WRITE) begin
                    item.operation = BUS_SNOOPED_WRITE;
                end
            end
            item.instruction = instruction;
            item.failing_state = failing_state;
            item.wait_cycles = latency;
            labels.push_back(trial);
            item.address = address[owner];
            item.data = write_data[owner];
            item.mask = mask[owner];
            item.fetch_address = fetch_address[owner];
            item.holders = holder;
            item.delays = pending_cycles;
            trials.push_back(item);
        endtask

        // Requester fields change after falling edges, between sampling edges.
        // Pending peers answer from held stub state until the command ends.
        task automatic transact(input int owner,
            input bus_request_t operation,
            input bit instruction,
            input int failing_state = -1);
            reference_state_t next_reference;
            snoop_response_t strongest;
            snoop_response_t expected_peer;
            int supplier;
            int dirty_supplier;
            int clean_supplier;
            int beats;
            int notices;
            int cycles;
            int memory_beats;
            bit answered;
            bit mem_read;
            bit mem_write;
            bit data_done;
            bit instruction_done;
            bit data_error;
            bit notify;
            bit done;
            bit target_done;
            bit captured;
            bit pending;
            bit pending_error;
            bit phase_active;
            bit request_ready;
            bit memory_done;
            bit source_ready;
            beat_t pending_data;
            bit target_error;
            beat_t expected_data;
            beat_t expected_store;
            byte_mask_t expected_mask;
            logic [31:0] expected_address;
            logic [31:0] line_base;
            snoop_command_t lookup;

            @(negedge clk);
            `BUS_CHECK(environments[environment_index].dut.state == R_IDLE, "transaction must start in IDLE");
            error_state = failing_state;
            request[owner] = operation;
            fetch[owner] = instruction;
            line_base = address[owner] & 32'hffff_fff0;
            expected_state = R_IDLE;
            strongest = SNOOP_MISS;
            expected_peer = SNOOP_MISS;
            supplier = -1;
            beats = 0;
            notices = 0;
            cycles = 0;
            memory_beats = 0;
            done = 0;
            captured = 0;
            pending = 0;
            pending_error = 0;
            pending_data = 0;
            while (!done) begin
                @(posedge clk);
                cycles++;
                `BUS_CHECK(cycles < 200, "transaction timeout");
                `BUS_CHECK(int'(environments[environment_index].dut.state) == int'(expected_state), "state sequence differs");
                state_visits[int'(expected_state)]++;
                next_reference = expected_state;
                mem_read = 0;
                mem_write = 0;
                data_done = 0;
                instruction_done = 0;
                data_error = 0;
                notify = 0;
                lookup = SNOOP_NONE;
                expected_address = address[owner];
                expected_store = write_data[owner];
                expected_mask = '1;
                expected_data = environments[environment_index].ramif.read_data;
                phase_active = !(expected_state inside {R_IDLE, R_SNOOP, R_SETTLE});
                request_ready = !REGISTERED_REQUEST || captured;
                memory_done = phase_active && request_ready && !pending &&
                    environments[environment_index].ramif.complete;
                source_ready = memory_done;
                target_done = REGISTERED_RESPONSE ? pending : memory_done;
                target_error = REGISTERED_RESPONSE ? pending_error :
                    environments[environment_index].ramif.error;
                case (expected_state)
                    R_IDLE: begin
                        if (instruction && operation == BUS_IDLE) begin
                            next_reference = R_FETCH;
                        end
                        else if (operation == BUS_WRITEBACK) begin
                            next_reference = R_WB_LOW;
                        end
                        else if (operation inside {BUS_UNCACHED_READ, BUS_UNCACHED_WRITE}) begin
                            next_reference = R_UNCACHED;
                        end
                        else begin
                            next_reference = R_SNOOP;
                        end
                    end

                    R_FETCH: begin
                        mem_read = 1;
                        expected_address = fetch_address[owner];
                        instruction_done = target_done;
                        if (target_done) begin
                            next_reference = R_IDLE;
                        end
                    end

                    R_UNCACHED: begin
                        mem_read = operation inside {BUS_UNCACHED_READ, BUS_SNOOPED_READ};
                        mem_write = operation inside {BUS_UNCACHED_WRITE, BUS_SNOOPED_WRITE};
                        expected_mask = mask[owner];
                        data_done = target_done;
                        data_error = target_error;
                        if (target_done) begin
                            next_reference = R_IDLE;
                        end
                    end

                    R_SNOOP: begin
                        lookup = operation inside {BUS_READ, BUS_SNOOPED_READ} ? SNOOP_READ : SNOOP_INVALIDATE;
                        answered = 1;
                        dirty_supplier = -1;
                        clean_supplier = -1;
                        strongest = SNOOP_MISS;
                        for (int peer = NUM_TILES - 1; peer >= 0; peer--) begin
                            if (peer != owner) begin
                                answered &= response[peer] != SNOOP_PENDING;
                                if (response[peer] > strongest) begin
                                    strongest = response[peer];
                                end
                                if (response[peer] == SNOOP_DIRTY) begin
                                    dirty_supplier = peer;
                                end
                                if (response[peer] == SNOOP_CLEAN) begin
                                    clean_supplier = peer;
                                end
                            end
                        end
                        if (answered) begin
                            if (operation == BUS_UPGRADE) begin
                                source_ready = 1;
                                if (!REGISTERED_RESPONSE || pending) begin
                                    data_done = 1;
                                    next_reference = R_IDLE;
                                end
                            end
                            else if (operation inside {BUS_SNOOPED_READ, BUS_SNOOPED_WRITE}) begin
                                supplier = dirty_supplier;
                                next_reference = dirty_supplier >= 0 ? R_DRAIN_LOW : R_UNCACHED;
                            end
                            else if (dirty_supplier >= 0) begin
                                supplier = dirty_supplier;
                                next_reference = R_FLUSH_LOW;
                            end
                            else if (clean_supplier >= 0 && CLEAN_LINE_SOURCE == FROM_PEER) begin
                                supplier = clean_supplier;
                                next_reference = R_TRANSFER_LOW;
                            end
                            else begin
                                next_reference = R_READ_LOW;
                            end
                        end
                        else begin
                            snoop_stalls++;
                        end
                    end

                    R_WB_LOW, R_WB_HIGH, R_READ_LOW, R_READ_HIGH: begin
                        mem_write = expected_state inside {R_WB_LOW, R_WB_HIGH};
                        mem_read = !mem_write;
                        data_done = target_done;
                        data_error = target_error;
                        if (target_done) begin
                            if (target_error || expected_state inside {R_WB_HIGH, R_READ_HIGH}) begin
                                next_reference = R_IDLE;
                            end
                            else begin
                                next_reference = reference_state_t'(int'(expected_state) + 1);
                            end
                        end
                    end

                    R_FLUSH_LOW, R_FLUSH_HIGH: begin
                        mem_write = 1;
                        expected_store = holder_beat(supplier, expected_state == R_FLUSH_HIGH);
                        expected_data = expected_store;
                        if (target_done) begin
                            notify = target_error;
                            if (target_error && expected_state == R_FLUSH_LOW) begin
                                next_reference = R_READ_LOW;
                            end
                            else begin
                                data_done = 1;
                                data_error = target_error;
                                next_reference = target_error ? R_SETTLE :
                                    (expected_state == R_FLUSH_LOW ? R_FLUSH_HIGH : R_IDLE);
                            end
                        end
                    end

                    R_DRAIN_LOW, R_DRAIN_HIGH: begin
                        mem_write = 1;
                        expected_address = line_base + (expected_state == R_DRAIN_HIGH ? 32'd8 : 32'd0);
                        expected_store = holder_beat(supplier, expected_state == R_DRAIN_HIGH);
                        if (target_done) begin
                            notify = target_error;
                            if (target_error) begin
                                data_done = 1;
                                data_error = 1;
                                next_reference = R_SETTLE;
                            end
                            else begin
                                next_reference = expected_state == R_DRAIN_HIGH ? R_UNCACHED : R_DRAIN_HIGH;
                            end
                        end
                    end

                    R_TRANSFER_LOW, R_TRANSFER_HIGH: begin
                        expected_data = holder_beat(supplier, expected_state == R_TRANSFER_HIGH);
                        source_ready = request_ready;
                        if (request_ready && (!REGISTERED_RESPONSE || pending)) begin
                            data_done = 1;
                            next_reference = expected_state == R_TRANSFER_LOW ? R_TRANSFER_HIGH : R_IDLE;
                        end
                    end

                    // The supplier can still change its request in this cycle.
                    R_SETTLE: begin
                        next_reference = R_IDLE;
                    end
                endcase

                mem_read &= request_ready && !pending;
                mem_write &= request_ready && !pending;
                if (REGISTERED_RESPONSE && pending) begin
                    expected_data = pending_data;
                end

                `BUS_CHECK((environments[environment_index].ramif.valid && environments[environment_index].ramif.operation != MEMORY_WRITE) == mem_read && (environments[environment_index].ramif.valid && environments[environment_index].ramif.operation == MEMORY_WRITE) == mem_write, "memory enables");
                if (mem_read || mem_write) begin
                    `BUS_CHECK((environments[environment_index].ramif.operation == MEMORY_FETCH) == (expected_state == R_FETCH), "instruction qualifier");
                end
                if (mem_read || mem_write) begin
                    `BUS_CHECK(environments[environment_index].ramif.address == expected_address, "memory address");
                    `BUS_CHECK(environments[environment_index].ramif.byte_enable == expected_mask, "memory byte mask");
                    if (expected_state == R_FETCH) begin
                        `BUS_CHECK(environments[environment_index].ramif.write_data == 0, "fetch write payload stays constant");
                    end
                    if (mem_write) begin
                        `BUS_CHECK(environments[environment_index].ramif.write_data == expected_store, "memory write payload");
                    end
                    if (memory_done) begin
                        memory_beats++;
                    end
                end
                for (int tile = 0; tile < NUM_TILES; tile++) begin
                    snoop_command_t expected_command;
                    expected_command = tile == owner ? SNOOP_NONE : lookup;
                    if (notify && tile == supplier) begin
                        expected_command = SNOOP_WRITE_FAILED;
                    end
                    `BUS_CHECK(command[tile] == expected_command, $sformatf("tile %0d snoop command", tile));
                    if (command[tile] != SNOOP_NONE) begin
                        `BUS_CHECK(snoop_address[tile][31:4] == line_base[31:4], "snoop line address");
                    end
                end
                for (int tile = 0; tile < REQUESTERS; tile++) begin
                    `BUS_CHECK(request_wait[tile] == !(tile == owner && data_done), "completion owner or timing");
                    `BUS_CHECK(request_error[tile] == (tile == owner && data_done && data_error), "data error");
                    `BUS_CHECK(fetch_wait[tile] == !(tile == owner && instruction_done), "fetch completion owner");
                    `BUS_CHECK(fetch_error[tile] == (tile == owner && instruction_done && target_error), "fetch error");
                end
                if (data_done && !data_error && operation inside {BUS_READ, BUS_READ_EXCLUSIVE, BUS_UNCACHED_READ, BUS_SNOOPED_READ}) begin
                    `BUS_CHECK(read_data[owner] == expected_data, "requester read payload");
                end
                if (instruction_done && !target_error) begin
                    `BUS_CHECK(fetch_data[owner] == expected_data, "instruction payload");
                end
                if (data_done && operation inside {BUS_READ, BUS_READ_EXCLUSIVE}) begin
                    `BUS_CHECK(shared[owner] == (expected_peer > SNOOP_MISS), "shared refill result");
                end
                if (notify) begin
                    notices++;
                    failure_notices++;
                end
                if (data_done || instruction_done) begin
                    beats++;
                    completions++;
                end
                if ($test$plusargs("trace")) begin
                    $display("BUS trial=%s t=%0t state=%s owner=%0d mem=%b%b a=%08x mask=%02x response=%s done=%b error=%b",
                        trial, $time, environments[environment_index].dut.state.name(), owner, (environments[environment_index].ramif.valid && environments[environment_index].ramif.operation != MEMORY_WRITE), (environments[environment_index].ramif.valid && environments[environment_index].ramif.operation == MEMORY_WRITE),
                        environments[environment_index].ramif.address, environments[environment_index].ramif.byte_enable, environments[environment_index].ramif.complete, data_done || instruction_done, data_error);
                end
                done = expected_state != R_IDLE && next_reference == R_IDLE;
                if (expected_state == R_SNOOP && answered) begin
                    expected_peer = strongest;
                end
                if (expected_state == R_FLUSH_LOW && notify) begin
                    expected_peer = SNOOP_MISS;
                end
                // The independent adapter model holds a phase while request
                // capture or response delivery adds its cycle. Only a
                // target edge contributes a memory operation.
                if (REGISTERED_RESPONSE && source_ready && !pending) begin
                    pending_error = environments[environment_index].ramif.error;
                    pending_data = expected_data;
                    pending = 1;
                end
                else begin
                    pending = 0;
                end
                if (REGISTERED_REQUEST && phase_active && !captured) begin
                    captured = 1;
                end
                if (phase_active && next_reference != expected_state) begin
                    captured = 0;
                end
                expected_state = next_reference;
                @(negedge clk);
                if (instruction && operation == BUS_IDLE) begin
                    write_data[owner] = ~write_data[owner];
                    mask[owner] = ~mask[owner];
                end
                if (data_done && !done && operation != BUS_UPGRADE) begin
                    address[owner] = line_base + 32'd8;
                    write_data[owner] = holder_beat(owner, 1);
                end
            end
            `BUS_CHECK(beats == ((operation inside {BUS_READ, BUS_READ_EXCLUSIVE, BUS_WRITEBACK} &&
                !(failing_state inside {R_READ_LOW, R_WB_LOW})) ? 2 : 1), "transaction beat count");
            `BUS_CHECK(notices == (failing_state inside {R_FLUSH_LOW, R_FLUSH_HIGH, R_DRAIN_LOW, R_DRAIN_HIGH} ? 1 : 0), "failure notification count");
            if (operation inside {BUS_SNOOPED_READ, BUS_SNOOPED_WRITE}) begin
                `BUS_CHECK(memory_beats == (supplier < 0 ? 1 : (failing_state == R_DRAIN_LOW ? 1 :
                    (failing_state == R_DRAIN_HIGH ? 2 : 3))), "nonallocating drain/final beat count");
            end
            transactions++;
            transaction_kind[instruction && operation == BUS_IDLE ? 9 : int'(operation)]++;
            request[owner] = BUS_IDLE;
            fetch[owner] = 0;
            error_state = -1;
            #1;
            `BUS_CHECK(environments[environment_index].dut.state == R_IDLE, "missing IDLE cycle after last beat");
            `BUS_CHECK(!environments[environment_index].ramif.valid, "memory active in inter-transaction IDLE");
            $display("PASS bus trial=%s owner=%0d request=%s latency=%0d beats=%0d memory_beats=%0d notices=%0d",
                trial, owner, operation.name(), latency, beats, memory_beats, notices);
        endtask

        task automatic prepare(input int owner);
            for (int tile = 0; tile < REQUESTERS; tile++) begin
                request[tile] = BUS_IDLE;
                address[tile] = 32'h8000_0200 + 32'(owner * 16);
                write_data[tile] = holder_beat(tile, 0);
                mask[tile] = 8'h96; // Sparse byte lanes expose mask routing.
                fetch[tile] = 0;
                fetch_address[tile] = 32'h0000_0100 + 32'(tile * 8);
                if (tile < NUM_TILES) begin
                    holder[tile] = SNOOP_MISS;
                    pending_cycles[tile] = 0;
                end
            end
        endtask

        task automatic arbitration;
            int served[REQUESTERS];
            int total;
            int minimum;
            int last_owner;
            int idle_cycles;
            bit have_data;
            trial = "continuous_round_robin_data_before_fetch";
            prepare(0);
            latency = 2;
            for (int tile = 0; tile < REQUESTERS; tile++) begin
                request[tile] = BUS_UNCACHED_READ;
                fetch[tile] = tile < NUM_TILES;
                address[tile] = 32'h4000_0000 + 32'(tile * 8);
                served[tile] = 0;
            end
            total = 0;
            last_owner = -1;
            idle_cycles = 0;
            have_data = 1;
            while (total < REQUESTERS * 6) begin
                @(posedge clk);
                if (environments[environment_index].dut.state == R_IDLE) begin
                    idle_cycles++;
                end
                for (int tile = 0; tile < REQUESTERS; tile++) begin
                    if (!request_wait[tile] || !fetch_wait[tile]) begin
                        `BUS_CHECK(idle_cycles >= 1, "no IDLE cycle between arbitration transactions");
                        `BUS_CHECK(!request_wait[tile] == (have_data || tile >= NUM_TILES), "tile fetch displaced its data");
                        if (last_owner >= 0) begin
                            `BUS_CHECK(tile == (last_owner + 1) % REQUESTERS, "round-robin order");
                        end
                        minimum = served[0];
                        for (int peer = 1; peer < REQUESTERS; peer++) begin
                            if (served[peer] < minimum) begin
                                minimum = served[peer];
                            end
                        end
                        `BUS_CHECK(served[tile] == minimum, "tile served twice while another waits");
                        served[tile]++;
                        last_owner = tile;
                        idle_cycles = 0;
                        total++;
                    end
                end
                @(negedge clk);
                if (total == REQUESTERS * 3) begin
                    for (int tile = 0; tile < REQUESTERS; tile++) begin
                        if (tile < NUM_TILES) begin
                            request[tile] = BUS_IDLE;
                        end
                    end
                    have_data = 0;
                end
            end
            for (int tile = 0; tile < REQUESTERS; tile++) begin
                fetch[tile] = 0;
                request[tile] = BUS_IDLE;
            end
            `BUS_CHECK(environments[environment_index].dut.state == R_IDLE, "arbitration final IDLE");
            $display("PASS bus trial=%s transactions=%0d per_requester=%0d", trial, total, served[0]);
        endtask

        // Both masters present writes to one beat together, each with its own
        // sparse mask; every lane keeps the data of the master whose mask
        // selects it, and lanes neither selects keep memory's value.
        task automatic master_masks;
            // Variables rather than constants: environments without a second
            // master elaborate this task without calling it.
            int first;
            int second;
            beat_t original;
            beat_t expected;
            bit [1:0] completed;
            int edges;
            first = NUM_TILES;
            second = NUM_TILES + 1;
            for (int cacheable = 0; cacheable < 2; cacheable++) begin
                trial = $sformatf("two_master_masks_cacheable_%0d", cacheable);
                prepare(0);
                latency = 2;
                address[first] = cacheable ? memory_map_pkg::RAM_BASE + 32'h310 : 32'h4000_0310;
                address[second] = address[first];
                write_data[first] = 64'h1111_1111_1111_1111;
                write_data[second] = 64'h2222_2222_2222_2222;
                mask[first] = 8'h15;
                mask[second] = 8'hc2;
                original = memory_at(address[first]);
                expected = original;
                for (int lane = 0; lane < 8; lane++) begin
                    if (mask[first][lane]) begin
                        expected[8*lane +: 8] = write_data[first][8*lane +: 8];
                    end
                    if (mask[second][lane]) begin
                        expected[8*lane +: 8] = write_data[second][8*lane +: 8];
                    end
                end
                request[first] = cacheable ? BUS_SNOOPED_WRITE : BUS_UNCACHED_WRITE;
                request[second] = request[first];
                completed = '0;
                edges = 0;
                while (completed != 2'b11) begin
                    @(posedge clk);
                    for (int master = 0; master < 2; master++) begin
                        if (!completed[master] && !request_wait[first + master]) begin
                            `BUS_CHECK(!request_error[first + master], "two-master masked write error");
                            completed[master] = 1'b1;
                        end
                    end
                    edges++;
                    // Two masked beats with zero-wait peers finish well inside 100 edges.
                    `BUS_CHECK(edges <= 100, "two-master masked writes stalled");
                    @(negedge clk);
                    for (int master = 0; master < 2; master++) begin
                        if (completed[master]) begin
                            request[first + master] = BUS_IDLE;
                        end
                    end
                end
                `BUS_CHECK(memory_at(address[first]) == expected,
                    $sformatf("two-master masked writes left %016x, expected %016x", memory_at(address[first]), expected));
                $display("PASS bus trial=%s", trial);
            end
        endtask

        initial begin
            int owner;
            int peer;
            int selection;
            bus_request_t operation;
            trial = "reset";
            expected_state = R_IDLE;
            prepare(0);
            repeat (3) begin
                @(negedge clk);
            end
            for (int tile = 0; tile < NUM_TILES; tile++) begin
                `BUS_CHECK(request_wait[tile] && fetch_wait[tile] && command[tile] == SNOOP_NONE, "reset outputs");
            end
            n_rst = 1;
            for (int wait_cycles = 0; wait_cycles <= 5; wait_cycles++) begin
                latency = wait_cycles;
                prepare(0);
                trial = "fetch";
                enqueue(0, BUS_IDLE, 1);
                prepare(0);
                trial = "uncached_masked_write";
                enqueue(0, BUS_UNCACHED_WRITE, 0);
                prepare(0);
                trial = "uncached_masked_read";
                enqueue(0, BUS_UNCACHED_READ, 0);
                prepare(0);
                trial = "writeback_two_beats";
                enqueue(0, BUS_WRITEBACK, 0);
                prepare(0);
                trial = "read_all_miss";
                enqueue(0, BUS_READ, 0);
                prepare(0);
                trial = "upgrade";
                enqueue(0, BUS_UPGRADE, 0);
                if (NUM_TILES > 1) begin
                    owner = NUM_TILES - 1;
                    prepare(owner);
                    for (int tile = 0; tile < owner; tile++) begin
                        holder[tile] = SNOOP_CLEAN;
                    end
                    pending_cycles[0] = 4;
                    trial = "clean_lowest_holder_stretched_snoop";
                    enqueue(owner, BUS_READ, 0);
                    for (int exclusive = 0; exclusive < 2; exclusive++) begin
                        prepare(owner);
                        holder[0] = SNOOP_DIRTY;
                        trial = exclusive ? "dirty_read_exclusive" : "dirty_read";
                        enqueue(owner, exclusive ? BUS_READ_EXCLUSIVE : BUS_READ, 0);
                    end
                    for (int writing = 0; writing < 2; writing++) begin
                        for (int dirty = 0; dirty < 2; dirty++) begin
                            prepare(owner);
                            address[owner] = memory_map_pkg::RAM_BASE + 32'h208;
                            holder[0] = dirty ? SNOOP_DIRTY : SNOOP_CLEAN;
                            pending_cycles[0] = 3;
                            trial = $sformatf("uncached_tile_write_%0d_dirty_%0d", writing, dirty);
                            enqueue(owner, writing ? BUS_SNOOPED_WRITE : BUS_SNOOPED_READ, 0);
                        end
                    end
                end
            end
            latency = 3;
            for (int failure = 1; failure <= 9; failure++) begin
                if (failure == R_SNOOP || (failure inside {R_FLUSH_LOW, R_FLUSH_HIGH} && NUM_TILES == 1)) begin
                    continue;
                end
                prepare(0);
                operation = BUS_READ;
                if (failure == R_FETCH) begin
                    operation = BUS_IDLE;
                end
                else if (failure == R_UNCACHED) begin
                    operation = BUS_UNCACHED_READ;
                end
                else if (failure inside {R_WB_LOW, R_WB_HIGH}) begin
                    operation = BUS_WRITEBACK;
                end
                else if (failure inside {R_FLUSH_LOW, R_FLUSH_HIGH}) begin
                    holder[1] = SNOOP_DIRTY;
                end
                trial = $sformatf("error_state_%0d", failure);
                enqueue(0, operation, failure == R_FETCH, failure);
            end
            prepare(0);
            trial = "uncached_write_error";
            enqueue(0, BUS_UNCACHED_WRITE, 0, R_UNCACHED);
            if (NUM_TILES > 1) begin
                for (int writing = 0; writing < 2; writing++) begin
                    for (int failure = 0; failure < 3; failure++) begin
                        owner = NUM_TILES - 1;
                        prepare(owner);
                        holder[0] = SNOOP_DIRTY;
                        trial = $sformatf("uncached_tile_write_%0d_failure_%0d", writing, failure);
                        enqueue(owner, writing ? BUS_SNOOPED_WRITE : BUS_SNOOPED_READ, 0,
                            failure == 0 ? R_DRAIN_LOW : (failure == 1 ? R_DRAIN_HIGH : R_UNCACHED));
                    end
                end
            end
            for (int master = 0; master < NUM_MASTERS; master++) begin
                for (int waits = 0; waits <= 5; waits++) begin
                    latency = waits;
                    for (int writing = 0; writing < 2; writing++) begin
                        for (int cacheable = 0; cacheable < 2; cacheable++) begin
                            for (int resident = 0; resident < 3; resident++) begin
                                owner = NUM_TILES + master;
                                prepare(owner);
                                address[owner] = cacheable ? memory_map_pkg::RAM_BASE + 32'h208 : 32'h4000_0208;
                                `BUS_CHECK(memory_map_pkg::is_cacheable(address[owner]) == cacheable, "master classification fixture");
                                holder[NUM_TILES - 1] = resident == 2 ? SNOOP_DIRTY :
                                    (resident == 1 ? SNOOP_CLEAN : SNOOP_MISS);
                                pending_cycles[0] = 3;
                                operation = cacheable ? (writing ? BUS_SNOOPED_WRITE : BUS_SNOOPED_READ) :
                                    (writing ? BUS_UNCACHED_WRITE : BUS_UNCACHED_READ);
                                trial = $sformatf("master_%0d_write_%0d_cacheable_%0d_holder_%0d", master, writing, cacheable, resident);
                                enqueue(owner, operation, 0);
                            end
                        end
                        for (int failure = 0; failure < 3; failure++) begin
                            owner = NUM_TILES + master;
                            prepare(owner);
                            address[owner] = memory_map_pkg::RAM_BASE + 32'h218;
                            holder[0] = SNOOP_DIRTY;
                            operation = writing ? BUS_SNOOPED_WRITE : BUS_SNOOPED_READ;
                            trial = $sformatf("master_%0d_write_%0d_failure_%0d", master, writing, failure);
                            enqueue(owner, operation, 0, failure == 0 ? R_DRAIN_LOW : (failure == 1 ? R_DRAIN_HIGH : R_UNCACHED));
                        end
                    end
                end
            end
            begin
                transaction_t item;
                item.owner = -1; // This queue entry runs sustained arbitration.
                trials.push_back(item);
                labels.push_back("arbitration");
            end
            if (NUM_MASTERS == 2) begin
                transaction_t item;
                item.owner = -2; // This queue entry runs both masters' masked writes together.
                trials.push_back(item);
                labels.push_back("two_master_masks");
            end
            for (int iteration = 0; iteration < (NUM_MASTERS == 0 ? STRESS_TRANSACTIONS : STRESS_TRANSACTIONS / 5); iteration++) begin
                owner = $urandom_range(0, NUM_TILES - 1);
                prepare(owner);
                latency = $urandom_range(0, 5);
                operation = bus_request_t'($urandom_range(1, 6));
                selection = $urandom_range(0, 3);
                peer = (owner + 1) % NUM_TILES;
                if (NUM_TILES > 1 && operation inside {BUS_READ, BUS_READ_EXCLUSIVE, BUS_UPGRADE}) begin
                    holder[peer] = selection == 0 && operation != BUS_UPGRADE ? SNOOP_DIRTY :
                        (selection == 1 ? SNOOP_CLEAN : SNOOP_MISS);
                    pending_cycles[peer] = $urandom_range(0, 4);
                end
                trial = $sformatf("mixed_%0d", iteration);
                enqueue(owner, operation, 0);
            end
            while (trials.size() > 0) begin
                transaction_t item;
                item = trials.pop_front();
                trial = labels.pop_front();
                if (item.owner == -2) begin
                    master_masks();
                end
                else if (item.owner < 0) begin
                    arbitration();
                end
                else begin
                    prepare(item.owner);
                    latency = item.wait_cycles;
                    address[item.owner] = item.address;
                    write_data[item.owner] = item.data;
                    mask[item.owner] = item.mask;
                    fetch_address[item.owner] = item.fetch_address;
                    holder = item.holders;
                    pending_cycles = item.delays;
                    transact(item.owner, item.operation, item.instruction, item.failing_state);
                end
            end
            // Reset abandons a stalled live beat; no response may escape reset.
            prepare(0);
            latency = 5;
            request[0] = BUS_UNCACHED_READ;
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 0;
            #1;
            for (int tile = 0; tile < NUM_TILES; tile++) begin
                `BUS_CHECK(request_wait[tile] && fetch_wait[tile] && command[tile] == SNOOP_NONE, "reset during transaction");
            end
            `BUS_CHECK(!environments[environment_index].ramif.valid, "memory command during reset");
            $display("PASS atomic_snoop_bus_tb tiles=%0d masters=%0d source=%0d request_stage=%0d response_stage=%0d transactions=%0d completions=%0d reads=%0d writes=%0d errors=%0d notices=%0d snoop_stalls=%0d",
                NUM_TILES, NUM_MASTERS, CLEAN_LINE_SOURCE, REGISTERED_REQUEST, REGISTERED_RESPONSE, transactions, completions, memory_reads, memory_writes,
                memory_errors, failure_notices, snoop_stalls);
            for (int kind = 1; kind < 10; kind++) begin
                $display("COVER bus request_kind=%0d transactions=%0d", kind, transaction_kind[kind]);
            end
            for (int state_index = 0; state_index < 16; state_index++) begin
                $display("COVER bus state=%0d cycles=%0d", state_index, state_visits[state_index]);
            end
            done = 1;
        end

        initial begin
            #2000000;
            if (!done) begin
                $fatal(1, "bus timeout tiles=%0d source=%0d trial=%s", NUM_TILES, CLEAN_LINE_SOURCE, trial);
            end
        end
