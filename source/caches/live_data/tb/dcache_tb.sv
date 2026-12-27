`timescale 1ns/1ps
`include "riscv_pkg.vh"
`include "core_memory_pkg.vh"
`include "dcache_uarch_pkg.vh"
`include "memory_map_pkg.vh"
`include "memory_bus_pkg.vh"
`include "cache_fabric_if.vh"
`include "dcache_if.vh"
`include "coherent_bus_if.vh"

// Each trial instantiates a dcache with its own INDEX_W, WAYS and LINE_BYTES over a
// byte-array RAM model at RAM_BASE and an 8-byte uncached beat at MMIO_BASE that
// wait 0-2 cycles per beat and fail one chosen beat address, for reads or for
// writes, while poisoned. A monitor checks idle coherence outputs, fabric request
// stability while stalled, and that each line transfer presents its beats in
// address order from the line's first byte with every byte lane selected. The
// program checks that WAYS lines of one set stay resident, that a conflicting line
// stays resident, that evicting a dirty line writes LINE_BYTES / 8 beats before
// the refill, uncached MMIO byte-lane framing and errors, failed refill non-install
// and write-back error reporting during clean, line-lock handshaking and snoop
// reporting, then random byte, halfword and word loads and stores over conflicting
// sets with poisoned beats and cleans. Every load returns the hart's last stored
// value, an access faults only on a poisoned refill or uncached beat, clean and
// halt keep clean_done and flushed mutually exclusive, and after each clean and
// the final halt RAM matches the hart's view. A failed write-back drops its line,
// so the bench then reloads that line's expected bytes from RAM. A trial whose
// test lines exceed installed RAM prints SKIP.
// Trial key (INDEX_W, WAYS, LINE_BYTES): 0 (2,1,8), 1 (2,2,16), 2 (1,4,32),
// 3 (2,8,64), 4 (3,2,64), 5 (1,4,8), 6 the manifest geometry.
// Run: make sim source/caches/live_data/component.toml BENCH=dcache_tb
module dcache_tb;
    import riscv_pkg::*;
    import core_memory_pkg::*;
    import memory_bus_pkg::*;

    localparam int TRIALS = 7;

    function automatic int trial_index_w(input int trial);
        case (trial)
            0, 1, 3: begin
                return 2;
            end

            2, 5: begin
                return 1;
            end

            4: begin
                return 3;
            end

            default: begin
                return dcache_uarch_pkg::DIDX_W;
            end
        endcase
    endfunction

    function automatic int trial_ways(input int trial);
        case (trial)
            0: begin
                return 1;
            end

            1, 4: begin
                return 2;
            end

            2, 5: begin
                return 4;
            end

            3: begin
                return 8;
            end

            default: begin
                return dcache_uarch_pkg::DWAYS;
            end
        endcase
    endfunction

    function automatic int trial_line_bytes(input int trial);
        case (trial)
            0, 5: begin
                return 8;
            end

            1: begin
                return 16;
            end

            2: begin
                return 32;
            end

            3, 4: begin
                return 64;
            end

            default: begin
                return dcache_uarch_pkg::DLINE_BYTES;
            end
        endcase
    endfunction

    wire [TRIALS-1:0] trial_done;
    wire [TRIALS-1:0] trial_skipped;

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials_
        localparam int INDEX_W = trial_index_w(trial);
        localparam int WAYS = trial_ways(trial);
        localparam int LINE_BYTES = trial_line_bytes(trial);
        localparam int SETS = 1 << INDEX_W;
        localparam int BEATS = LINE_BYTES / 8;
        localparam int TEST_SETS = SETS < 4 ? SETS : 4; // sets the random phase visits
        localparam int TAGS = 2 * WAYS + 1; // tags per set the program uses
        localparam longint SET_STRIDE = longint'(SETS) * LINE_BYTES; // bytes between lines of one set
        localparam longint SPAN = TAGS * SET_STRIDE; // bytes from RAM_BASE the program uses
        localparam bit FITS = SPAN <= longint'(`PRISM_RAM_BYTES);
        localparam int MODEL_BYTES = FITS ? int'(SPAN) : 8;
        localparam int WAIT = trial % 3; // waiting cycles before each beat completes
        localparam word_t RAM_BASE = memory_map_pkg::RAM_BASE;
        localparam word_t DEVICE_ADDR = memory_map_pkg::MMIO_BASE; // 8-byte uncached beat

        logic finished = 1'b0;
        logic skipped = 1'b0;
        assign trial_done[trial] = finished;
        assign trial_skipped[trial] = skipped;

        logic clk = 0;
        logic n_rst = 0;
        always #5 clk = !clk;
        dcache_if request();
        cache_fabric_if bus();
        coherent_bus_if coherent();
        logic lock_wait_drive = 1'b0;
        coherence_pkg::snoop_command_t snoop_cmd_drive = coherence_pkg::SNOOP_NONE;
        word_t snoop_addr_drive = '0;
        assign coherent.shared = 1'b0;
        assign coherent.upgrade_wait = 1'b0;
        assign coherent.lock_wait = lock_wait_drive;
        assign coherent.snoop_command = snoop_cmd_drive;
        assign coherent.snoop_address = snoop_addr_drive;
        dcache #(.INDEX_W(INDEX_W), .WAYS(WAYS), .LINE_BYTES(LINE_BYTES)) DUT(clk, n_rst, request, bus, coherent);

        // Tasks drive and sample the hart port through these signals.
        logic read_enable = 1'b0;
        logic write_enable = 1'b0;
        logic lock_drive = 1'b0;
        access_size_t size = ACCESS_WORD;
        word_t address = RAM_BASE;
        word_t write_data = '0;
        logic clean = 1'b0;
        logic halt = 1'b0;
        wire hit = request.hit;
        wire fault = request.access_fault;
        wire [31:0] read_data = request.read_data;
        wire clean_done = request.clean_done;
        wire flushed = request.flushed;
        assign request.read_enable = read_enable;
        assign request.write_enable = write_enable;
        assign request.size = size;
        assign request.address = address;
        assign request.write_data = write_data;
        assign request.clean = clean;
        assign request.halt = halt;
        assign request.lock = lock_drive;
        assign request.probe_accept = 1'b0;
        assign request.probe_address = '0;
        assign request.probe_size = ACCESS_WORD;

        logic [7:0] memory[MODEL_BYTES]; // RAM from RAM_BASE
        logic [7:0] expected[MODEL_BYTES]; // the hart's view of the same bytes
        beat_t device_beat = 64'hfedcba98_76543210; // uncached beat at DEVICE_ADDR
        beat_t device_expected = 64'hfedcba98_76543210;
        int age = 0; // waiting cycles of the current beat
        logic stalled = 1'b0; // previous edge held an active stalled fabric request
        logic saved_read = 1'b0;
        logic saved_write = 1'b0;
        word_t saved_address = '0;
        beat_t saved_wdata = '0;
        byte_mask_t saved_mask = '0;
        int read_beats = 0; // completed read beats, including failed ones
        int write_beats = 0; // completed write beats, including failed ones
        int wb_errors = 0; // writeback_failed pulses observed
        word_t last_wb_error_line = '0;
        int line_beat = 0; // beats of the current line transfer completed so far
        word_t line_start = '0; // first byte of the line being transferred
        logic poisoned = 1'b0;
        logic poison_write = 1'b0; // the poisoned beat fails writes rather than reads
        word_t poison = '0; // beat address that fails while poisoned
        logic data_request;
        logic completion;
        logic in_device;
        int offset; // bus.data_address - RAM_BASE
        assign data_request = bus.data_read || bus.data_write;
        assign completion = data_request && !bus.data_wait;
        assign in_device = bus.data_address == DEVICE_ADDR && !memory_map_pkg::is_cacheable(bus.data_address);
        assign offset = int'(bus.data_address - RAM_BASE);

        function automatic beat_t memory_beat(input word_t beat_address);
            beat_t beat;
            int base;
            base = int'(beat_address - RAM_BASE);
            for (int lane = 0; lane < 8; lane++) begin
                beat[8 * lane +: 8] = base >= 0 && base + lane < MODEL_BYTES ? memory[base + lane] : 8'hxx;
            end
            return beat;
        endfunction

        assign bus.data_wait = age < WAIT;
        assign bus.data_error = poisoned && bus.data_address == poison && (poison_write ? bus.data_write : bus.data_read);
        always_comb begin
            bus.data_read_data = in_device ? device_beat : memory_beat(bus.data_address);
        end

        // Line transfers run their beats in order from the line's first byte;
        // a failed beat ends the transfer. Stalled requests stay stable.
        always @(posedge clk) begin
            if (!n_rst) begin
                age <= 0;
                stalled <= 1'b0;
            end
            else begin
                assert (coherent.request == coherence_pkg::COHERENT_NONE &&
                    coherent.snoop_response == coherence_pkg::SNOOP_MISS &&
                    coherent.snoop_line == '0)
                else begin
                    $fatal(1, "Trial %0d: dcache drove unexpected coherence outputs", trial);
                end

                if (stalled) begin
                    assert (bus.data_read == saved_read && bus.data_write == saved_write &&
                        bus.data_address == saved_address && bus.data_write_data == saved_wdata &&
                        bus.data_mask == saved_mask)
                    else begin
                        $fatal(1, "Trial %0d: fabric request changed while stalled", trial);
                    end
                end

                if (!data_request) begin
                    age <= 0;
                    stalled <= 1'b0;
                end
                else if (bus.data_wait) begin
                    age <= age + 1;
                    stalled <= 1'b1;
                    saved_read <= bus.data_read;
                    saved_write <= bus.data_write;
                    saved_address <= bus.data_address;
                    saved_wdata <= bus.data_write_data;
                    saved_mask <= bus.data_mask;
                end
                else begin
                    age <= 0;
                    stalled <= 1'b0;
                    if (in_device) begin
                        assert (line_beat == 0)
                        else begin
                            $fatal(1, "Trial %0d: uncached beat interrupted line transfer", trial);
                        end
                    end
                    else begin
                        assert (bus.data_mask == 8'hff && offset >= 0 && offset + 8 <= MODEL_BYTES)
                        else begin
                            $fatal(1, "Trial %0d: beat at %08x mask %02x outside the cached test lines", trial,
                                bus.data_address, bus.data_mask);
                        end
                        if (line_beat == 0) begin
                            assert (offset % LINE_BYTES == 0)
                            else begin
                                $fatal(1, "Trial %0d: line transfer starts at %08x inside a line", trial,
                                    bus.data_address);
                            end
                            line_start <= bus.data_address;
                        end
                        else begin
                            assert (bus.data_address == line_start + 8 * line_beat)
                            else begin
                                $fatal(1, "Trial %0d: beat %0d at %08x, expected %08x", trial, line_beat,
                                    bus.data_address, line_start + 8 * line_beat);
                            end
                        end
                        line_beat <= bus.data_error || line_beat + 1 == BEATS ? 0 : line_beat + 1;
                    end

                    if (bus.data_read) begin
                        read_beats <= read_beats + 1;
                    end
                    else begin
                        write_beats <= write_beats + 1;
                    end

                    if (bus.data_write && !bus.data_error) begin
                        for (int lane = 0; lane < 8; lane++) begin
                            if (in_device) begin
                                if (bus.data_mask[lane]) begin
                                    device_beat[8 * lane +: 8] <= bus.data_write_data[8 * lane +: 8];
                                end
                            end
                            else begin
                                memory[offset + lane] <= bus.data_write_data[8 * lane +: 8];
                            end
                        end
                    end
                end
            end

            // A lost line holds whatever RAM accepted; the next access refills it.
            if (n_rst && request.writeback_failed) begin
                wb_errors <= wb_errors + 1;
                last_wb_error_line <= request.writeback_failed_line;
                assert (request.writeback_failed_line % LINE_BYTES == 0)
                else begin
                    $fatal(1, "Trial %0d: lost line %08x is not line-aligned", trial, request.writeback_failed_line);
                end
                for (int byte_index = 0; byte_index < LINE_BYTES; byte_index++) begin
                    expected[int'(request.writeback_failed_line - RAM_BASE) + byte_index] =
                        memory[int'(request.writeback_failed_line - RAM_BASE) + byte_index];
                end
            end
        end

        function automatic word_t line_address(input int tag, input int set);
            return RAM_BASE + word_t'(longint'(tag) * SET_STRIDE + set * LINE_BYTES);
        endfunction

        // Runs one access until hit or access_fault. A load must return the
        // hart's view; a store updates it. Returns 1 on a fault.
        task automatic access(input word_t target, input access_size_t access_size, input bit store,
                input word_t value, output bit faulted);
            int cycles;
            int bytes;
            int base;
            bit uncached_target;
            word_t view;
            bytes = access_size == ACCESS_BYTE ? 1 : (access_size == ACCESS_HALF ? 2 : 4);
            uncached_target = !memory_map_pkg::is_cacheable(target);
            base = uncached_target ? int'(target[2:0]) : int'(target - RAM_BASE);
            view = '0;
            for (int lane = 0; lane < bytes; lane++) begin
                view[8 * lane +: 8] = uncached_target ? device_expected[8 * (base + lane) +: 8] :
                    expected[base + lane];
            end
            @(negedge clk);
            address = target;
            size = access_size;
            write_data = value;
            read_enable = !store;
            write_enable = store;
            cycles = 0;
            #1;
            while (!hit && !fault) begin
                @(negedge clk);
                #1;
                cycles++;
                assert (cycles < 40 + 8 * BEATS)
                else begin
                    $fatal(1, "Trial %0d: access at %08x timed out", trial, target);
                end
            end
            faulted = fault;
            assert (!(hit && fault))
            else begin
                $fatal(1, "Trial %0d: hit and access_fault together at %08x", trial, target);
            end
            if (fault) begin
                if (uncached_target) begin
                    assert (poisoned && poison == (target & ~word_t'(7)) && poison_write == store)
                    else begin
                        $fatal(1, "Trial %0d: uncached access at %08x faulted without a failing beat", trial, target);
                    end
                end
                else begin
                    assert (poisoned && !poison_write && poison - (target & ~word_t'(LINE_BYTES - 1)) < LINE_BYTES)
                    else begin
                        $fatal(1, "Trial %0d: access at %08x faulted without a failing refill beat", trial, target);
                    end
                end
            end
            else if (store) begin
                for (int lane = 0; lane < bytes; lane++) begin
                    if (uncached_target) begin
                        device_expected[8 * (base + lane) +: 8] = value[8 * lane +: 8];
                    end
                    else begin
                        expected[base + lane] = value[8 * lane +: 8];
                    end
                end
            end
            else begin
                assert (read_data == view)
                else begin
                    $fatal(1, "Trial %0d: load %0d bytes at %08x returned %08x, expected %08x", trial, bytes,
                        target, read_data, view);
                end
            end
            @(negedge clk);
            read_enable = 1'b0;
            write_enable = 1'b0;
        endtask

        task automatic load(input int tag, input int set, input int expected_reads, input string label);
            int reads_before;
            bit faulted;
            reads_before = read_beats;
            access(line_address(tag, set) + 4, ACCESS_WORD, 1'b0, '0, faulted);
            assert (!faulted && read_beats - reads_before == expected_reads)
            else begin
                $fatal(1, "Trial %0d: %s read %0d beats, expected %0d", trial, label, read_beats - reads_before,
                    expected_reads);
            end
        endtask

        // Cleans every dirty line, then compares RAM with the hart's view.
        task automatic maintain(input bit terminal);
            int cycles;
            @(negedge clk);
            clean = !terminal;
            halt = terminal;
            cycles = 0;
            #1;
            while (!(terminal ? flushed : clean_done)) begin
                if (terminal) begin
                    assert (!clean_done)
                    else begin
                        $fatal(1, "Trial %0d: clean_done asserted during halt", trial);
                    end
                end
                else begin
                    assert (!flushed)
                    else begin
                        $fatal(1, "Trial %0d: flushed asserted during clean", trial);
                    end
                end
                @(negedge clk);
                #1;
                cycles++;
                assert (cycles < 200 + SETS * (1 + WAYS * (BEATS + 2) * (WAIT + 1)))
                else begin
                    $fatal(1, "Trial %0d: maintenance did not complete", trial);
                end
            end
            @(negedge clk);
            for (int byte_index = 0; byte_index < MODEL_BYTES; byte_index++) begin
                assert (memory[byte_index] == expected[byte_index])
                else begin
                    $fatal(1, "Trial %0d: RAM byte %08x is %02x after maintenance, expected %02x", trial,
                        RAM_BASE + byte_index, memory[byte_index], expected[byte_index]);
                end
            end
            clean = 1'b0;
            @(negedge clk);
        endtask

        initial begin
            bit faulted;
            int reads_before;
            int writes_before;
            word_t locked_word;
            for (int byte_index = 0; byte_index < MODEL_BYTES; byte_index++) begin
                memory[byte_index] = 8'(byte_index * 37 + trial);
                expected[byte_index] = memory[byte_index];
            end
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1'b1;
            if (!FITS) begin
                $display("SKIP: dcache_tb trial %0d needs %0d bytes of installed RAM", trial, SPAN);
                skipped = 1'b1;
                finished = 1'b1;
            end
            wait (FITS);

            // One set holds WAYS lines; each costs one refill of BEATS beats.
            for (int tag = 0; tag < WAYS; tag++) begin
                load(tag, 0, BEATS, "first fill");
            end
            for (int tag = 0; tag < WAYS; tag++) begin
                load(tag, 0, 0, "resident way");
            end

            // Every policy installs the conflicting line. Only recency policies
            // protect the last hit when the set has multiple ways.
            load(0, 0, 0, "touched line");
            load(WAYS, 0, BEATS, "conflicting fill");
            load(WAYS, 0, 0, "conflicting line");
            if (WAYS > 1 && (dcache_uarch_pkg::POLICY == cache_replacement_pkg::LRU ||
                    dcache_uarch_pkg::POLICY == cache_replacement_pkg::TREE_PLRU)) begin
                load(0, 0, 0, "recent line after a conflicting fill");
            end

            // Evicting a dirty line writes its BEATS beats before the refill.
            for (int tag = 0; tag < WAYS; tag++) begin
                access(line_address(tag, SETS - 1) + LINE_BYTES - 4, ACCESS_WORD, 1'b1, 32'h5a000000 | tag, faulted);
            end
            reads_before = read_beats;
            writes_before = write_beats;
            load(WAYS, SETS - 1, BEATS, "refill over a dirty line");
            assert (write_beats - writes_before == BEATS)
            else begin
                $fatal(1, "Trial %0d: dirty eviction wrote %0d beats, expected %0d", trial,
                    write_beats - writes_before, BEATS);
            end
            maintain(1'b0);

            // Uncached MMIO reads and writes bypass the cache and preserve byte lanes.
            if (!memory_map_pkg::is_cacheable(DEVICE_ADDR)) begin
                reads_before = read_beats;
                writes_before = write_beats;
                access(DEVICE_ADDR + 32'd4, ACCESS_WORD, 1'b0, '0, faulted);
                assert (!faulted && read_beats == reads_before + 1)
                else begin
                    $fatal(1, "Trial %0d: uncached word read failed", trial);
                end
                access(DEVICE_ADDR + 32'd1, ACCESS_BYTE, 1'b1, 32'h0000_00ab, faulted);
                assert (!faulted && write_beats == writes_before + 1 && device_beat == device_expected)
                else begin
                    $fatal(1, "Trial %0d: uncached byte write mismatch: got %016x expected %016x", trial,
                        device_beat, device_expected);
                end
                access(DEVICE_ADDR, ACCESS_HALF, 1'b0, '0, faulted);
                assert (!faulted && read_beats == reads_before + 2)
                else begin
                    $fatal(1, "Trial %0d: uncached halfword read failed", trial);
                end

                poisoned = 1'b1;
                poison_write = 1'b0;
                poison = DEVICE_ADDR;
                access(DEVICE_ADDR, ACCESS_WORD, 1'b0, '0, faulted);
                assert (faulted)
                else begin
                    $fatal(1, "Trial %0d: uncached read error did not raise access_fault", trial);
                end
                poison_write = 1'b1;
                access(DEVICE_ADDR, ACCESS_WORD, 1'b1, 32'hdead_beef, faulted);
                assert (faulted && device_beat == device_expected)
                else begin
                    $fatal(1, "Trial %0d: uncached write error did not fault cleanly", trial);
                end
                poisoned = 1'b0;
            end

            // Failed refills must never install a valid line, on either first or last beat.
            poisoned = 1'b1;
            poison_write = 1'b0;
            poison = line_address(WAYS + 1, 0);
            access(line_address(WAYS + 1, 0), ACCESS_WORD, 1'b0, '0, faulted);
            assert (faulted)
            else begin
                $fatal(1, "Trial %0d: refill first-beat error did not raise access_fault", trial);
            end
            poisoned = 1'b0;
            load(WAYS + 1, 0, BEATS, "retry after first-beat refill error");

            if (BEATS > 1) begin
                poisoned = 1'b1;
                poison_write = 1'b0;
                poison = line_address(WAYS + 1, SETS - 1) + word_t'((BEATS - 1) * 8);
                access(line_address(WAYS + 1, SETS - 1), ACCESS_WORD, 1'b0, '0, faulted);
                assert (faulted)
                else begin
                    $fatal(1, "Trial %0d: refill last-beat error did not raise access_fault", trial);
                end
                poisoned = 1'b0;
                load(WAYS + 1, SETS - 1, BEATS, "retry after last-beat refill error");
            end

            // A failed write-back during clean reports the line and drops it.
            access(line_address(WAYS + 1, 0), ACCESS_WORD, 1'b1, 32'h55aa_55aa, faulted);
            assert (!faulted)
            else begin
                $fatal(1, "Trial %0d: store before writeback error failed", trial);
            end
            poisoned = 1'b1;
            poison_write = 1'b1;
            poison = line_address(WAYS + 1, 0);
            wb_errors = 0;
            maintain(1'b0);
            poisoned = 1'b0;
            assert (wb_errors == 1 && last_wb_error_line == line_address(WAYS + 1, 0))
            else begin
                $fatal(1, "Trial %0d: writeback error report mismatch: count=%0d line=%08x", trial,
                    wb_errors, last_wb_error_line);
            end
            load(WAYS + 1, 0, BEATS, "refill after failed clean writeback");

            // Line lock handshake and snoop reporting (dcache_if.vh).
            access(line_address(0, 0), ACCESS_WORD, 1'b0, '0, faulted);
            assert (!faulted)
            else begin
                $fatal(1, "Trial %0d: warmup load before lock check failed", trial);
            end
            @(negedge clk);
            lock_wait_drive = 1'b1;
            lock_drive = 1'b1;
            address = line_address(0, 0);
            @(posedge clk);
            #1;
            assert (coherent.lock && coherent.lock_address == line_address(0, 0) && request.lock_wait)
            else begin
                $fatal(1, "Trial %0d: lock request not forwarded while waiting", trial);
            end
            @(negedge clk);
            lock_wait_drive = 1'b0;
            @(posedge clk);
            #1;
            assert (coherent.lock && !request.lock_wait)
            else begin
                $fatal(1, "Trial %0d: lock grant did not clear lock_wait", trial);
            end
            @(negedge clk);
            locked_word = 32'h0bad_c0de ^ word_t'(trial);
            size = ACCESS_WORD;
            write_data = locked_word;
            write_enable = 1'b1;
            #1;
            assert (request.hit)
            else begin
                $fatal(1, "Trial %0d: locked warm store did not hit", trial);
            end
            for (int lane = 0; lane < 4; lane++) begin
                expected[lane] = locked_word[8 * lane +: 8];
            end
            @(posedge clk);
            #1;
            assert (request.lock_wait)
            else begin
                $fatal(1, "Trial %0d: lock_wait did not rise after locked write", trial);
            end
            @(negedge clk);
            write_enable = 1'b0;
            @(posedge clk);
            #1;
            assert (!coherent.lock && request.lock_wait)
            else begin
                $fatal(1, "Trial %0d: lock did not end after locked write", trial);
            end
            @(negedge clk);
            lock_drive = 1'b0;

            snoop_cmd_drive = coherence_pkg::SNOOP_INVALIDATE;
            snoop_addr_drive = line_address(1, 0);
            @(posedge clk);
            #1;
            assert (request.snooped && request.snooped_address == line_address(1, 0))
            else begin
                $fatal(1, "Trial %0d: snoop invalidate report mismatch: snooped=%b addr=%08x", trial,
                    request.snooped, request.snooped_address);
            end
            @(negedge clk);
            snoop_cmd_drive = coherence_pkg::SNOOP_READ;
            snoop_addr_drive = line_address(0, 0);
            @(posedge clk);
            #1;
            assert (request.snooped && request.snooped_address == line_address(0, 0))
            else begin
                $fatal(1, "Trial %0d: snoop read report mismatch: snooped=%b addr=%08x", trial,
                    request.snooped, request.snooped_address);
            end
            @(negedge clk);
            snoop_cmd_drive = coherence_pkg::SNOOP_NONE;
            @(posedge clk);
            #1;
            assert (!request.snooped)
            else begin
                $fatal(1, "Trial %0d: snoop report did not clear", trial);
            end

            // Random traffic over conflicting lines with poisoned beats and cleans.
            for (int step = 0; step < 600; step++) begin
                access_size_t access_size;
                int bytes;
                word_t target;
                case ($urandom_range(2, 0))
                    0: begin
                        access_size = ACCESS_BYTE;
                    end

                    1: begin
                        access_size = ACCESS_HALF;
                    end

                    default: begin
                        access_size = ACCESS_WORD;
                    end
                endcase
                bytes = access_size == ACCESS_BYTE ? 1 : (access_size == ACCESS_HALF ? 2 : 4);
                target = line_address($urandom_range(TAGS - 1, 0), $urandom_range(TEST_SETS - 1, 0)) +
                    word_t'(bytes * $urandom_range(LINE_BYTES / bytes - 1, 0));
                if ($urandom_range(23, 0) == 0) begin
                    poisoned = !poisoned;
                    poison_write = $urandom_range(1, 0);
                    poison = line_address($urandom_range(TAGS - 1, 0), $urandom_range(TEST_SETS - 1, 0)) +
                        word_t'(8 * $urandom_range(BEATS - 1, 0));
                end
                if ($urandom_range(79, 0) == 0) begin
                    maintain(1'b0);
                end
                access(target, access_size, $urandom_range(1, 0), $urandom, faulted);
            end
            poisoned = 1'b0;
            maintain(1'b1);
            finished = 1'b1;
        end
    end

    initial begin
        string trials[2]; // [0] trials that ran, [1] trials that printed SKIP
        wait (&trial_done === 1'b1);
        for (int trial = 0; trial < TRIALS; trial++) begin
            trials[trial_skipped[trial]] = {trials[trial_skipped[trial]], $sformatf(" (%0d,%0d,%0d)",
                trial_index_w(trial), trial_ways(trial), trial_line_bytes(trial))};
        end
        if (trials[1] == "") begin
            $display("PASS: dcache_tb ran geometry%s", trials[0]);
        end
        else begin
            $display("PASS: dcache_tb ran geometry%s; skipped%s", trials[0], trials[1]);
        end
        $finish;
    end
endmodule
