// Each trial instantiates an icache with its own INDEX_W, WAYS and LINE_BYTES over
// an address-derived memory that waits 0-2 cycles per beat and fails one chosen
// beat address while poisoned; a failing beat carries inverted words. A monitor
// checks that each refill presents its line's beats in address order from the
// line's first byte and holds each address while it waits. The program checks
// that every hit returns memory's word and beat, that WAYS lines of one set stay resident,
// that the conflicting line stays resident, that a refill
// failing on its last beat leaves no stale hit in the replaced way, that
// invalidation during a refill stops after the current beat and clears every
// line, and random fetch, poison and invalidation traffic over conflicting sets.
// icache_tb.sv gives the key of each trial.
// Run: make sim source/caches/instruction/component.toml BENCH=icache_tb

        logic done = 1'b0;
        string trials = ""; // Geometry of each trial, for the PASS line.
        wire [TRIALS-1:0] trial_done;

        for (genvar trial = 0; trial < TRIALS; trial++) begin : trials_
            localparam int INDEX_W = trial_index_w(trial);
            localparam int WAYS = trial_ways(trial);
            localparam int LINE_BYTES = trial_line_bytes(trial);
            localparam int SETS = 1 << INDEX_W;
            localparam int BEATS = LINE_BYTES / 8;
            localparam int WORDS = LINE_BYTES / 4;
            localparam int TEST_SETS = SETS < 4 ? SETS : 4; // sets the random phase visits
            localparam word_t SET_STRIDE = word_t'(SETS) * word_t'(LINE_BYTES); // bytes between lines of one set
            localparam int WAIT = trial % 3; // waiting cycles before each beat completes
            // Tags 0..2*WAYS must be distinct; a manifest geometry with fewer tag bits skips.
            localparam bit FITS = 32 - INDEX_W - $clog2(LINE_BYTES) > $clog2(2 * WAYS + 1);
            logic finished = 1'b0;
            assign trial_done[trial] = finished;

            logic clk = 0;
            logic n_rst = 0;
            always #5 clk = !clk;
            icache_if fetch();
            cache_fabric_if bus();
            icache #(.INDEX_W(INDEX_W), .WAYS(WAYS), .LINE_BYTES(LINE_BYTES)) DUT(clk, n_rst, fetch, bus);
            // Tasks drive and sample the fetch port through these signals.
            word_t fetch_address = '0;
            logic fetch_enable = 1'b0;
            logic fetch_invalidate = 1'b0;
            wire fetch_hit = fetch.hit;
            wire fetch_fault = fetch.access_fault;
            wire [31:0] fetch_data = fetch.read_data;
            wire [63:0] fetch_beat = fetch.read_beat;
            wire invalidate_done = fetch.invalidate_done;
            wire refill_pending = bus.instruction_read;
            assign fetch.address = fetch_address;
            assign fetch.read_enable = fetch_enable;
            assign fetch.invalidate = fetch_invalidate;
            assign fetch.defer_ready = 1'b0;

            int age = 0; // waiting cycles of the current beat
            int beats = 0; // completed beats, including failed ones
            int line_beat = 0; // beats of the current refill completed so far
            word_t refill_line = '0; // first byte of the line being refilled
            word_t held_address = '0;
            logic poisoned = 1'b0;
            word_t poison = '0; // beat address that fails while poisoned

            function automatic word_t memory_word(input word_t address);
                return 32'h80000000 ^ address ^ (word_t'(trial) << 24);
            endfunction

            function automatic word_t line_address(input int tag, input int set, input int word = 0);
                return word_t'(tag) * SET_STRIDE + word_t'(set * LINE_BYTES + 4 * word);
            endfunction

            assign bus.instruction_wait = age < WAIT;
            assign bus.instruction_error = poisoned && bus.instruction_address == poison;
            assign bus.instruction_data = {memory_word(bus.instruction_address + 4),
                memory_word(bus.instruction_address)} ^ {64{bus.instruction_error}};

            // A refill reads its line's beats in order from the line's first
            // byte; a cycle without a request ends it.
            always @(posedge clk) begin
                if (!n_rst || !bus.instruction_read) begin
                    age <= 0;
                    line_beat <= 0;
                end
                else begin
                    if (age == 0) begin
                        held_address <= bus.instruction_address;
                    end
                    else begin
                        assert (bus.instruction_address == held_address)
                        else begin
                            $fatal(1, "Trial %0d: refill address changed under wait", trial);
                        end
                    end
                    if (line_beat == 0) begin
                        assert (bus.instruction_address % LINE_BYTES == 0)
                        else begin
                            $fatal(1, "Trial %0d: refill starts at %08x inside a line", trial,
                                bus.instruction_address);
                        end
                        refill_line <= bus.instruction_address;
                    end
                    else begin
                        assert (bus.instruction_address == refill_line + 8 * line_beat)
                        else begin
                            $fatal(1, "Trial %0d: refill beat %0d at %08x, expected %08x", trial, line_beat,
                                bus.instruction_address, refill_line + 8 * line_beat);
                        end
                    end
                    if (bus.instruction_wait) begin
                        age <= age + 1;
                    end
                    else begin
                        age <= 0;
                        beats <= beats + 1;
                        assert (line_beat < BEATS)
                        else begin
                            $fatal(1, "Trial %0d: refill exceeded %0d beats", trial, BEATS);
                        end
                        line_beat <= line_beat + 1;
                    end
                end
            end

            // Fetches one word until hit or access_fault and returns 1 on a
            // fault. A hit must return memory's word and beat.
            task automatic fetch_word(input word_t address, output bit faulted);
                int cycles;
                @(negedge clk);
                fetch_address = address;
                fetch_enable = 1'b1;
                cycles = 0;
                #1;
                while (!fetch_hit && !fetch_fault) begin
                    @(negedge clk);
                    #1;
                    cycles++;
                    assert (cycles < 20 + 4 * BEATS)
                    else begin
                        $fatal(1, "Trial %0d: fetch of %08x timed out", trial, address);
                    end
                end
                faulted = fetch_fault;
                assert (!(fetch_hit && fetch_fault))
                else begin
                    $fatal(1, "Trial %0d: hit and access_fault together at %08x", trial, address);
                end
                if (fetch_hit) begin
                    check_instruction_hit(address, fetch_hit, fetch_fault, fetch_data, fetch_beat,
                        memory_word(address & ~32'h7), memory_word((address & ~32'h7) + 4));
                end
                @(negedge clk);
                fetch_enable = 1'b0;
            endtask

            // Fetches every word of a line and checks the refill beats it costs.
            task automatic fetch_line(input int tag, input int set, input int expected_beats, input string label);
                int beats_before;
                bit faulted;
                beats_before = beats;
                for (int word = 0; word < WORDS; word++) begin
                    fetch_word(line_address(tag, set, word), faulted);
                    assert (!faulted)
                    else begin
                        $fatal(1, "Trial %0d: %s faulted", trial, label);
                    end
                end
                assert (beats - beats_before == expected_beats)
                else begin
                    $fatal(1, "Trial %0d: %s took %0d beats, expected %0d", trial, label, beats - beats_before,
                        expected_beats);
                end
            endtask

            // Call at a falling edge.
            task automatic invalidate();
                int cycles;
                fetch_invalidate = 1'b1;
                cycles = 0;
                #1;
                while (!invalidate_done) begin
                    assert (!fetch_hit && !fetch_fault)
                    else begin
                        $fatal(1, "Trial %0d: lookup completed during invalidation", trial);
                    end
                    @(negedge clk);
                    #1;
                    cycles++;
                    assert (cycles < 20)
                    else begin
                        $fatal(1, "Trial %0d: invalidation did not acknowledge", trial);
                    end
                end
                assert (!refill_pending)
                else begin
                    $fatal(1, "Trial %0d: invalidation acknowledged with a refill outstanding", trial);
                end
                fetch_invalidate = 1'b0;
                fetch_enable = 1'b0;
                @(negedge clk);
            endtask

            initial begin
                bit faulted;
                int beats_before;
                int fault_line; // line number of the last fetch that faulted, or -1
                fetch_address = '0;
                fetch_enable = 1'b0;
                fetch_invalidate = 1'b0;
                repeat (2) begin
                    @(negedge clk);
                end
                n_rst = 1'b1;
                if (!FITS) begin
                    $display("SKIP: icache_tb geometry trial %0d needs more than %0d tag bits", trial,
                        32 - INDEX_W - $clog2(LINE_BYTES));
                    finished = 1'b1;
                end
                wait (FITS);

                // One set holds WAYS lines; each costs one refill of BEATS beats.
                for (int tag = 0; tag < WAYS; tag++) begin
                    fetch_line(tag, 0, BEATS, "first fill");
                end
                for (int tag = 0; tag < WAYS; tag++) begin
                    fetch_line(tag, 0, 0, "resident way");
                end

                // Every policy installs the conflicting line. Only recency policies
                // protect the last hit when the set has multiple ways.
                fetch_line(0, 0, 0, "touched line");
                fetch_line(WAYS, 0, BEATS, "conflicting fill");
                fetch_line(WAYS, 0, 0, "conflicting line");
                if (WAYS > 1 && (icache_uarch_pkg::POLICY == cache_replacement_pkg::LRU ||
                        icache_uarch_pkg::POLICY == cache_replacement_pkg::TREE_PLRU)) begin
                    fetch_line(0, 0, 0, "recent line after a conflicting fill");
                end

                // A refill failing on its last beat has already overwritten the
                // replaced way's earlier rows; that way must not hit afterwards.
                // The fault holds without a retry, then a clean refill succeeds.
                for (int tag = 0; tag < WAYS; tag++) begin
                    fetch_line(tag, SETS - 1, BEATS, "fill beats_before failure");
                end
                poison = line_address(WAYS, SETS - 1, WORDS - 2);
                poisoned = 1'b1;
                beats_before = beats;
                fetch_word(line_address(WAYS, SETS - 1), faulted);
                assert (faulted && beats - beats_before == BEATS)
                else begin
                    $fatal(1, "Trial %0d: last-beat failure faulted=%0d after %0d beats", trial, faulted,
                        beats - beats_before);
                end
                fetch_word(line_address(WAYS, SETS - 1), faulted);
                assert (faulted && beats - beats_before == BEATS)
                else begin
                    $fatal(1, "Trial %0d: held fault retried or cleared", trial);
                end
                poisoned = 1'b0;
                for (int tag = 0; tag < WAYS; tag++) begin
                    for (int word = 0; word < WORDS; word++) begin
                        fetch_word(line_address(tag, SETS - 1, word), faulted);
                        assert (!faulted)
                        else begin
                            $fatal(1, "Trial %0d: resident line faulted after a failed refill", trial);
                        end
                    end
                end
                fetch_line(WAYS, SETS - 1, BEATS, "retry after failure");

                // Invalidation during a refill completes the current beat, ends
                // the refill and clears every line.
                @(negedge clk);
                fetch_address = line_address(2 * WAYS, 0);
                fetch_enable = 1'b1;
                beats_before = beats;
                while (beats == beats_before) begin
                    @(negedge clk);
                end
                invalidate();
                assert (beats - beats_before <= (BEATS > 1 ? 2 : 1))
                else begin
                    $fatal(1, "Trial %0d: invalidation let the refill run %0d beats", trial, beats - beats_before);
                end
                fetch_line(2 * WAYS, 0, BEATS, "line refilled after invalidation");
                fetch_line(0, 0, BEATS, "line invalidated while resident");

                // Random traffic over conflicting lines of TEST_SETS sets, with
                // poisoned beats and invalidations. A fault needs a poisoned
                // beat in the fetched line, or a fault held from the previous fetch.
                fault_line = -1;
                for (int step = 0; step < 400; step++) begin
                    int tag;
                    int set;
                    int word;
                    int line;
                    tag = $urandom_range(2 * WAYS, 0);
                    set = $urandom_range(TEST_SETS - 1, 0);
                    word = $urandom_range(WORDS - 1, 0);
                    line = tag * SETS + set;
                    if ($urandom_range(15, 0) == 0) begin
                        poisoned = !poisoned;
                        poison = line_address($urandom_range(2 * WAYS, 0), $urandom_range(TEST_SETS - 1, 0),
                            2 * $urandom_range(BEATS - 1, 0));
                    end
                    if ($urandom_range(49, 0) == 0) begin
                        invalidate();
                        fault_line = -1;
                    end
                    fetch_word(line_address(tag, set, word), faulted);
                    if (faulted) begin
                        assert (line == fault_line || (poisoned && poison >= line_address(tag, set) &&
                            poison < line_address(tag, set) + LINE_BYTES))
                        else begin
                            $fatal(1, "Trial %0d: fault at %08x without a failing beat", trial,
                                line_address(tag, set, word));
                        end
                        fault_line = line;
                    end
                    else begin
                        fault_line = -1;
                    end
                end
                finished = 1'b1;
            end
        end

        initial begin
            wait (&trial_done === 1'b1);
            for (int trial = 0; trial < TRIALS; trial++) begin
                trials = {trials, $sformatf(" (%0d,%0d,%0d)", trial_index_w(trial), trial_ways(trial),
                    trial_line_bytes(trial))};
            end
            done = 1'b1;
        end
