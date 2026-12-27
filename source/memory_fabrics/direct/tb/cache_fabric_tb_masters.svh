// Drive two masters and the tile port against a RAM model with programmable
// waits and one failing beat address, and a snoop responder that holds one line
// INVALID, clean or dirty. Check that uncached master beats run unsnooped, that
// a cacheable beat looks the tile's line up once, that a dirty line reaches
// memory before the masked beat, that a rejected drain sends SNOOP_WRITE_FAILED
// and fails the master's beat without running it, that the tile's line
// transactions stay atomic, that a waiting master goes after the next tile beat,
// that the tile's lock keeps masters off its line and waits for a master on it,
// that an upgrade waits out a master transaction, including one granted on the
// cycle the upgrade rises, that a write-back paused between its beats keeps a
// waiting master off the port until its high beat, and that reset cancels a
// master transaction.
// Monitors check on every edge that no lookup follows a tile completion on the
// next edge and that nothing else reaches the port inside an open tile line.
// Run: make sim source/memory_fabrics/direct/fabric.toml BENCH=cache_fabric_tb

        localparam logic [31:0] LINE_A = memory_map_pkg::RAM_BASE + 32'h100;
        localparam logic [31:0] LINE_B = memory_map_pkg::RAM_BASE + 32'h200;
        localparam logic [31:0] DEVICE = 32'h4000_0040; // outside every cacheable region

        typedef enum logic [1:0] {HELD_INVALID, HELD_CLEAN, HELD_DIRTY} held_t;
        typedef struct packed {
            logic [31:0] address;
            logic write;
            byte_mask_t mask;
            beat_t data;
            logic error;
        } beat_record_t;

        // RAM model: 256 beats indexed by address bits 10:3.
        beat_t storage[256];
        int wait_cycles = 1;
        int age = 0;
        logic [31:0] fail_address = '1; // beat address that completes with error
        beat_record_t beats[$];

        // Snoop responder standing in for the tile's data cache.
        held_t held_state = HELD_INVALID;
        logic [31:LINE_OFFSET_W] held_line = '0;
        beat_t held_data[2];
        beat_t [LINE_BEATS-1:0] snapshot = '0;
        logic answered = 1'b0;
        snoop_response_t answer = SNOOP_MISS;
        int lookups = 0;
        int write_failures = 0;

        bit tile_line_open = 1'b0; // the tile's line transaction is between its beats
        bit tile_done_previous = 1'b0; // a tile transaction completed on the previous edge

        assign ramif.complete = ramif.valid && age >= wait_cycles;
        assign ramif.error = ramif.address == fail_address;
        assign ramif.read_data = storage[ramif.address[10:3]];

        assign coherent.snoop_response = answered ? answer : SNOOP_PENDING;
        assign coherent.snoop_line = snapshot;

        task automatic check(input bit condition, input string message);
            if (!condition) begin
                $fatal(1, "cache_fabric masters t=%0t beats=%0d: %s", $time, beats.size(), message);
            end
        endtask

        function automatic beat_t merge(input beat_t before_value, input beat_t value, input byte_mask_t mask);
            beat_t result;
            result = before_value;
            for (int lane = 0; lane < 8; lane++) begin
                if (mask[lane]) begin
                    result[8*lane +: 8] = value[8*lane +: 8];
                end
            end
            return result;
        endfunction

        // Target responses change after every participant samples this edge.
        always @(posedge clk) begin : memory_model
            beat_record_t record;
            if (n_rst && ramif.valid && ramif.complete) begin
                record = '{ramif.address, ramif.operation == MEMORY_WRITE, ramif.byte_enable, ramif.write_data,
                    ramif.error};
                #1;
                beats.push_back(record);
                if (record.write && !record.error) begin
                    storage[record.address[10:3]] = merge(storage[record.address[10:3]], record.data, record.mask);
                end
                age = 0;
            end
            else begin
                #1;
                age = n_rst && ramif.valid ? age + 1 : 0;
            end
        end

        // A lookup answers one edge later with the line's state before the
        // lookup, and the lookup edge makes the line SHARED or INVALID.
        always @(posedge clk) begin : snoop_responder
            bit hit;
            snoop_command_t command;
            logic [31:0] address;
            command = coherent.snoop_command;
            address = coherent.snoop_address;
            #1;
            if (!n_rst) begin
                answered = 1'b0;
            end
            else if (command inside {SNOOP_READ, SNOOP_INVALIDATE}) begin
                if (!answered) begin
                    hit = held_state != HELD_INVALID && held_line == address[31:LINE_OFFSET_W];
                    lookups++;
                    answered = 1'b1;
                    answer = !hit ? SNOOP_MISS : (held_state == HELD_DIRTY ? SNOOP_DIRTY : SNOOP_CLEAN);
                    snapshot = {held_data[1], held_data[0]};
                    if (hit) begin
                        held_state = command == SNOOP_READ ? HELD_CLEAN : HELD_INVALID;
                    end
                end
            end
            else begin
                answered = 1'b0;
                if (command == SNOOP_WRITE_FAILED) begin
                    write_failures++;
                    held_state = HELD_INVALID;
                end
            end
        end

        // The tile finishes its access on the edge after each completion, so no
        // lookup may be presented in the cycle that edge ends. Inside an open
        // line only the tile's own high beat reaches the port.
        always @(posedge clk) begin : monitors
            bit tile_done;
            if (n_rst) begin
                check(!(tile_done_previous && coherent.snoop_command != SNOOP_NONE),
                    "lookup on the edge after a tile completion");
                check(!tile_line_open || (coherent.snoop_command == SNOOP_NONE && m_ready == 0 &&
                    (!ramif.valid || ((bus.data_read || bus.data_write) && ramif.address == bus.data_address))),
                    "another requester inside the tile's line transaction");
            end
            tile_done = n_rst && (((bus.data_read || bus.data_write) && !bus.data_wait) ||
                (coherent.request == COHERENT_UPGRADE && !coherent.upgrade_wait));
            tile_done_previous = tile_done;
        end

        task automatic hold(input held_t state, input logic [31:0] line, input beat_t low, input beat_t high);
            held_state = state;
            held_line = line[31:LINE_OFFSET_W];
            held_data[0] = low;
            held_data[1] = high;
        endtask

        // Hold a master beat through completion and return after the memory model's 1 ns update.
        task automatic master_access(input int m, input bit writing, input logic [31:0] address,
            input byte_mask_t mask, input beat_t data, output beat_t result, output logic failed);
            logic [1:0] valid_next;
            logic [1:0] write_next;
            logic [1:0][31:0] address_next;
            logic [1:0][63:0] data_next;
            logic [1:0][7:0] mask_next;
            @(negedge clk);
            valid_next = m_valid;
            write_next = m_write;
            address_next = m_address;
            data_next = m_data;
            mask_next = m_mask;
            valid_next[m] = 1'b1;
            write_next[m] = writing;
            address_next[m] = address;
            data_next[m] = data;
            mask_next[m] = mask;
            m_write = write_next;
            m_address = address_next;
            m_data = data_next;
            m_mask = mask_next;
            m_valid = valid_next;
            #1;
            while (!m_ready[m]) begin
                @(negedge clk);
                #1;
            end
            result = m_read_data[m];
            failed = m_error[m];
            @(posedge clk);
            #2;
            valid_next = m_valid;
            valid_next[m] = 1'b0;
            m_valid = valid_next;
        endtask

        // Hold a tile beat through completion and return after the memory model's 1 ns update.
        task automatic tile_beat(input bit writing, input logic [31:0] address, input coherent_request_t request,
            output beat_t result);
            @(negedge clk);
            bus.data_read = !writing;
            bus.data_write = writing;
            bus.data_address = address;
            bus.data_mask = 8'hff;
            bus.data_write_data = {address, ~address};
            coherent.request = request;
            #1;
            while (bus.data_wait) begin
                @(negedge clk);
                #1;
            end
            result = bus.data_read_data;
            @(posedge clk);
            #2;
            bus.data_read = 1'b0;
            bus.data_write = 1'b0;
        endtask

        // A two-beat line transaction; the request stays raised between its beats.
        task automatic tile_line(input coherent_request_t request, input logic [31:0] line);
            beat_t ignored;
            tile_beat(request == COHERENT_WRITEBACK, line, request, ignored);
            tile_line_open = 1'b1;
            tile_beat(request == COHERENT_WRITEBACK, line | 32'h8, request, ignored);
            tile_line_open = 1'b0;
            coherent.request = COHERENT_NONE;
        endtask

        initial begin : stimulus
            beat_t result;
            logic failed;
            int lookups_before;
            int beats_before;
            int first_master_beat;
            int tile_beats_seen;
            bus.instruction_read = 1'b0;
            bus.instruction_address = '0;
            bus.data_read = 1'b0;
            bus.data_write = 1'b0;
            bus.data_address = '0;
            bus.data_write_data = '0;
            bus.data_mask = '0;
            coherent.request = COHERENT_NONE;
            coherent.lock = 1'b0;
            coherent.lock_address = '0;
            for (int index = 0; index < 256; index++) begin
                storage[index] = {32'(index) * 32'h0101_0101, ~(32'(index) * 32'h0303_0303)};
            end
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1'b1;

            // Uncached beats run without a lookup and keep their byte lanes.
            lookups_before = lookups;
            master_access(0, 0, DEVICE, 8'h0f, '0, result, failed);
            check(!failed && result == storage[DEVICE[10:3]], "uncached master read data");
            master_access(1, 1, DEVICE + 8, 8'hf0, 64'h1122_3344_5566_7788, result, failed);
            check(!failed && storage[8'((DEVICE + 8) >> 3)][63:32] == 32'h1122_3344, "uncached master write lanes");
            check(lookups == lookups_before && beats.size() == 2 && beats[0].mask == 8'h0f && beats[1].mask == 8'hf0,
                "uncached master beats");

            // A missing or clean line costs one lookup; a write invalidates it.
            hold(HELD_INVALID, LINE_A, '0, '0);
            master_access(0, 1, LINE_A, 8'h01, 64'h5a, result, failed);
            check(!failed && lookups == lookups_before + 1 && beats.size() == 3 && storage[LINE_A[10:3]][7:0] == 8'h5a,
                "write to a missing line");
            hold(HELD_CLEAN, LINE_A, storage[LINE_A[10:3]], storage[LINE_A[10:3] + 1]);
            master_access(1, 0, LINE_A + 8, 8'hff, '0, result, failed);
            check(!failed && result == storage[LINE_A[10:3] + 1] && held_state == HELD_CLEAN && beats.size() == 4,
                "read of a clean line");
            master_access(1, 1, LINE_A + 8, 8'h80, '1, result, failed);
            check(!failed && held_state == HELD_INVALID && beats.size() == 5, "write invalidates a clean line");

            // A dirty line drains, low beat then high, before the masked beat.
            hold(HELD_DIRTY, LINE_B, 64'haaaa_0000_aaaa_0000, 64'hbbbb_1111_bbbb_1111);
            beats_before = beats.size();
            master_access(0, 1, LINE_B + 8, 8'h0f, 64'h0000_0000_cccc_cccc, result, failed);
            check(!failed && beats.size() == beats_before + 3 && held_state == HELD_INVALID, "dirty write drains first");
            check(beats[beats_before].address == LINE_B && beats[beats_before].mask == 8'hff &&
                beats[beats_before].data == 64'haaaa_0000_aaaa_0000 && beats[beats_before + 1].address == LINE_B + 8 &&
                beats[beats_before + 1].data == 64'hbbbb_1111_bbbb_1111 && beats[beats_before + 2].mask == 8'h0f,
                "drain beat order and data");
            check(storage[LINE_B[10:3] + 1] == 64'hbbbb_1111_cccc_cccc, "masked beat merges over the drained line");
            hold(HELD_DIRTY, LINE_B, 64'h1234_5678_9abc_def0, 64'h0fed_cba9_8765_4321);
            beats_before = beats.size();
            master_access(1, 0, LINE_B, 8'hff, '0, result, failed);
            check(!failed && result == 64'h1234_5678_9abc_def0 && held_state == HELD_CLEAN &&
                beats.size() == beats_before + 3, "dirty read drains and returns the drained data");

            // A rejected drain loses the line and fails the master's beat before it runs.
            hold(HELD_DIRTY, LINE_A, 64'h7777, 64'h8888);
            fail_address = LINE_A + 8;
            beats_before = beats.size();
            fork
                master_access(0, 1, LINE_A, 8'hff, 64'h9999, result, failed);
                begin
                    // The tile withdraws an upgrade of the lost line in the
                    // cycle after SNOOP_WRITE_FAILED.
                    wait (coherent.snoop_command != SNOOP_NONE);
                    @(negedge clk);
                    coherent.request = COHERENT_UPGRADE;
                    bus.data_address = LINE_A;
                    do begin
                        @(posedge clk);
                        check(coherent.upgrade_wait, "upgrade granted before the tile handles its lost line");
                    end while (coherent.snoop_command != SNOOP_WRITE_FAILED);
                    @(posedge clk);
                    check(coherent.upgrade_wait, "upgrade granted while the tile handles its lost line");
                    #1;
                    coherent.request = COHERENT_NONE;
                end
            join
            check(failed && write_failures == 1 && held_state == HELD_INVALID && beats.size() == beats_before + 2 &&
                beats[beats_before + 1].error && storage[LINE_A[10:3]] == 64'h7777,
                "rejected drain fails the master beat without running it");
            fail_address = '1;

            // Line transactions stay atomic against masters at several target waits.
            for (int waits = 0; waits <= 2; waits++) begin
                wait_cycles = waits;
                hold(HELD_INVALID, LINE_B, '0, '0);
                fork
                    begin
                        repeat (3) begin
                            tile_line(COHERENT_READ_EXCLUSIVE, LINE_B);
                            tile_line(COHERENT_WRITEBACK, LINE_B);
                        end
                    end
                    begin
                        repeat (4) begin
                            beat_t value;
                            logic error;
                            master_access(0, 1, LINE_B + 8, 8'h0f, 64'h1, value, error);
                            check(!error, "master write between tile lines");
                        end
                    end
                    begin
                        repeat (4) begin
                            beat_t value;
                            logic error;
                            master_access(1, 0, LINE_B, 8'hff, '0, value, error);
                            check(!error, "master read between tile lines");
                        end
                    end
                join
            end
            wait_cycles = 1;

            // A master waiting when a tile beat completes goes before the tile's next beat.
            beats_before = beats.size();
            fork
                begin
                    repeat (6) begin
                        tile_beat(0, DEVICE + 32'h40, COHERENT_NONE, result);
                    end
                end
                begin
                    repeat (3) begin
                        beat_t value;
                        logic error;
                        master_access(0, 0, DEVICE + 32'h80, 8'hff, '0, value, error);
                    end
                end
                begin
                    repeat (3) begin
                        beat_t value;
                        logic error;
                        master_access(1, 0, DEVICE + 32'h88, 8'hff, '0, value, error);
                    end
                end
            join
            first_master_beat = -1;
            tile_beats_seen = 0;
            for (int index = beats_before; index < beats.size(); index++) begin
                if (beats[index].address == DEVICE + 32'h40) begin
                    tile_beats_seen++;
                end
                else if (first_master_beat < 0) begin
                    first_master_beat = index;
                    check(tile_beats_seen <= 1, "a waiting master yields to more than one tile beat");
                end
            end
            check(beats.size() == beats_before + 12, "every tile and master beat completes once");

            // A held lock keeps masters off its line only.
            @(negedge clk);
            coherent.lock = 1'b1;
            coherent.lock_address = LINE_A + 4;
            @(negedge clk);
            check(!coherent.lock_wait, "idle lock takes effect");
            beats_before = beats.size();
            fork
                begin
                    beat_t value;
                    logic error;
                    master_access(0, 1, LINE_A + 8, 8'hff, 64'h4444, value, error);
                    check(!coherent.lock, "master beat on the locked line runs before the lock drops");
                end
                begin
                    beat_t value;
                    logic error;
                    master_access(1, 1, LINE_B, 8'hff, 64'h5555, value, error);
                    repeat (20) begin
                        @(negedge clk);
                        check(m_valid[0] && coherent.snoop_command == SNOOP_NONE, "locked line reached by a master");
                    end
                    coherent.lock = 1'b0;
                end
            join
            check(beats.size() == beats_before + 2, "both master beats after the lock");

            // A lock on a master's line waits for its transaction.
            wait_cycles = 6;
            fork
                begin
                    beat_t value;
                    logic error;
                    master_access(0, 1, LINE_A, 8'hff, 64'h6666, value, error);
                end
                begin
                    wait (ramif.valid && ramif.address == LINE_A && m_valid[0]);
                    @(negedge clk);
                    coherent.lock = 1'b1;
                    coherent.lock_address = LINE_A;
                    while (m_valid[0]) begin
                        @(negedge clk);
                        check(coherent.lock_wait || !m_valid[0], "lock takes effect during a master beat on its line");
                    end
                    @(negedge clk);
                    check(!coherent.lock_wait, "lock takes effect after the master beat");
                    coherent.lock = 1'b0;
                end
            join

            // An upgrade waits out a master transaction.
            hold(HELD_INVALID, LINE_B, '0, '0);
            fork
                begin
                    beat_t value;
                    logic error;
                    master_access(1, 1, LINE_B, 8'hff, 64'h7777, value, error);
                end
                begin
                    wait (coherent.snoop_command != SNOOP_NONE);
                    @(negedge clk);
                    coherent.request = COHERENT_UPGRADE;
                    bus.data_address = LINE_A;
                    while (m_valid[1]) begin
                        #1;
                        check(coherent.upgrade_wait, "upgrade completes during a master transaction");
                        @(negedge clk);
                    end
                    #1;
                    check(!coherent.upgrade_wait, "upgrade completes after the master transaction");
                    @(posedge clk);
                    #1;
                    coherent.request = COHERENT_NONE;
                end
            join

            // An upgrade raised on the cycle that grants a master (when it is
            // the master's turn) waits for that master, and completes before
            // back-to-back master beats can starve it.
            hold(HELD_INVALID, LINE_B, '0, '0);
            fork
                begin
                    beat_t value;
                    logic error;
                    tile_beat(0, DEVICE + 32'h40, COHERENT_NONE, value);
                    // Wait one edge so the master's turn is set, then request
                    // an upgrade on the edge that grants master 1.
                    coherent.request = COHERENT_UPGRADE;
                    #1;
                    check(coherent.upgrade_wait, "upgrade completes on the edge that grants a master");
                    while (coherent.upgrade_wait) begin
                        @(negedge clk);
                        #1;
                    end
                    check(m_valid[0] ^ m_valid[1], "upgrade runs between the two waiting masters");
                    @(posedge clk);
                    #1;
                    coherent.request = COHERENT_NONE;
                end
                begin
                    beat_t value;
                    logic error;
                    master_access(1, 1, LINE_B, 8'hff, 64'h7777, value, error);
                end
                begin
                    // Hold master 0 continuously valid to verify it cannot
                    // starve the waiting upgrade after master 1 finishes.
                    beat_t value;
                    logic error;
                    @(negedge clk);
                    master_access(0, 0, DEVICE + 32'h80, 8'hff, '0, value, error);
                end
            join
            wait_cycles = 1;

            // A paced write-back holds both enables low between its beats;
            // a waiting master runs only after the delayed high beat.
            hold(HELD_INVALID, LINE_B, '0, '0);
            beats_before = beats.size();
            fork
                begin
                    beat_t ignored;
                    tile_beat(1, LINE_B, COHERENT_WRITEBACK, ignored);
                    tile_line_open = 1'b1;
                    repeat (6) begin
                        @(negedge clk);
                        #1;
                        check(beats.size() == beats_before + 1 && m_valid[0],
                            "a beat ran while the write-back paused between its beats");
                    end
                    tile_beat(1, LINE_B | 32'h8, COHERENT_WRITEBACK, ignored);
                    tile_line_open = 1'b0;
                    coherent.request = COHERENT_NONE;
                end
                begin
                    beat_t value;
                    logic error;
                    wait (beats.size() == beats_before + 1);
                    master_access(0, 0, DEVICE + 32'h40, 8'hff, '0, value, error);
                end
            join
            check(beats.size() == beats_before + 3 && beats[beats_before + 1].address == (LINE_B | 32'h8) &&
                beats[beats_before + 1].write && beats[beats_before + 2].address == DEVICE + 32'h40,
                "paced high beat completes before the waiting master");

            // Reset cancels a master transaction in progress.
            wait_cycles = 20;
            fork
                begin
                    @(negedge clk);
                    m_write = 2'b01;
                    m_address = {32'b0, LINE_A};
                    m_mask = {8'b0, 8'hff};
                    m_valid = 2'b01;
                end
                begin
                    wait (ramif.valid && ramif.address == LINE_A);
                    @(negedge clk);
                    n_rst = 1'b0;
                    m_valid = 2'b00;
                    #1;
                    check(!ramif.valid && m_ready == 0 && coherent.snoop_command == SNOOP_NONE,
                        "reset gates the port and the sideband");
                end
            join
            @(negedge clk);
            n_rst = 1'b1;
            wait_cycles = 0;
            master_access(0, 0, LINE_A, 8'hff, '0, result, failed);
            check(!failed, "master beat after reset");

            $display("PASS cache_fabric case=masters beats=%0d lookups=%0d", beats.size(), lookups);
            done = 1'b1;
        end

        initial begin
            #200000;
            check(done, "case timeout");
        end
