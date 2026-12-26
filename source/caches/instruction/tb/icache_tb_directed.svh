// A direct-mapped I-cache with eight-byte lines and the manifest's set count
// receives address-derived refill words, three-cycle waits and injected errors.
// Error beats carry inverted words, so installing one returns a wrong instruction.
// Checks resident/conflict hits with their word and whole beat, held and
// redirected faults, a fault kept across a disabled lookup of another line,
// invalidation that hides and clears a held fault,
// and invalidation that drains refills and acknowledges once; reset cancels
// requests and invalidates resident lines. Lines 2 GiB apart stay distinct, a
// redirected successful refill installs only its saved line, a failed refill
// over a resident conflicting line retries instead of hitting, and invalidation
// exposes rewritten memory at both words of each tested line. Walks visit every
// index through 4096 lines. Larger caches use the first and last indices and
// each index bit set alone and cleared alone.
// Run: make sim source/caches/instruction/component.toml BENCH=icache_tb

        logic done = 1'b0;
        localparam int TAG_W = 32 - IIDX_W - 3; // Eight-byte lines.
        localparam word_t LINES = 32'd1 << IIDX_W;
        localparam int WALK_LINES = LINES <= 4096 ? LINES : 2 + 2 * IIDX_W;

        function automatic word_t line_address(input word_t tag_value, input word_t index_value,
                                               input bit upper_word = 0);
            return {tag_value[TAG_W-1:0], index_value[IIDX_W-1:0], upper_word, 2'b00};
        endfunction

        function automatic word_t walk_index(input int position);
            word_t single_bit;
            if (LINES <= 4096) begin
                return word_t'(position);
            end
            if (position == 0) begin
                return '0;
            end
            if (position == 1) begin
                return LINES - 32'd1;
            end
            single_bit = 32'd1 << ((position - 2) / 2);
            if (position % 2 == 0) begin
                return single_bit;
            end
            return (LINES - 32'd1) ^ single_bit;
        endfunction

        localparam word_t BASE_LINE = '0; // line_address(0, 0)
        logic clk=0;
        logic n_rst=0;
        always #5 clk=~clk;
        icache_if fetch();
        cache_fabric_if bus();
        icache #(.INDEX_W(IIDX_W), .WAYS(1), .LINE_BYTES(8)) DUT(clk,n_rst,fetch,bus);
        assign fetch.defer_ready = 1'b0;
        int age=0;
        int beats=0;
        logic inject_fault = 0;
        word_t fault_line;
        word_t active_address=0;
        word_t generation=0; // XORed into every memory word; a change models rewritten code
        function automatic word_t memory_word(input word_t addr, input word_t memory_generation);
            return 32'h80000000 ^ addr ^ memory_generation;
        endfunction
        function automatic word_t instruction(input word_t addr);
            return memory_word(addr, generation);
        endfunction
        assign directed.bus.instruction_error = inject_fault && directed.bus.instruction_address == fault_line;
        assign directed.bus.instruction_wait=age<3;
        assign directed.bus.instruction_data={memory_word(directed.bus.instruction_address+4, generation),
            memory_word(directed.bus.instruction_address, generation)} ^ {64{directed.bus.instruction_error}};
        always @(posedge clk) begin
            if(!n_rst || !directed.bus.instruction_read) begin
                age<=0;
            end
            else begin
                if(age==0) begin
                    active_address<=directed.bus.instruction_address;
                end
                else begin
                    assert(directed.bus.instruction_address==active_address)
                    else begin
                        $fatal(1,"Refill address changed under wait");
                    end
                end

                age<=age+1;
                if(!directed.bus.instruction_wait) begin
                    beats<=beats+1;
                end
            end
        end
        task automatic read_instruction(input word_t address);
            int count;
            @(negedge clk);
            directed.fetch.address=address;
            directed.fetch.read_enable=1;
            count=0;
            #1;
            while(!directed.fetch.hit) begin
                @(negedge clk);
                #1;
                count++;
                assert(count<20)
                else begin
                    $fatal(1,"I-cache timeout");
                end
            end
            check_instruction_hit(address, directed.fetch.hit, directed.fetch.access_fault,
                directed.fetch.read_data, directed.fetch.read_beat, instruction(address & ~32'h7),
                instruction((address & ~32'h7) + 4));
        endtask
        initial begin
            int before_reset_beats;

            directed.fetch.address = BASE_LINE;
            directed.fetch.read_enable=0;
            directed.fetch.invalidate=0;
            repeat(2) begin
                @(negedge clk);
            end
            n_rst=1;
            // The second word shares the first refill. Reversing the walk checks
            // residency before a different tag replaces index zero.
            for (int pos = 0; pos < WALK_LINES; pos++) begin
                read_instruction(line_address(0, walk_index(pos)));
                read_instruction(line_address(0, walk_index(pos), 1));
            end

            assert(beats==WALK_LINES)
            else begin
                $fatal(1,"Expected one refill per line, got %0d",beats);
            end

            for (int pos = WALK_LINES - 1; pos >= 0; pos--) begin
                read_instruction(line_address(0, walk_index(pos), 1));
                read_instruction(line_address(0, walk_index(pos)));
            end

            assert(beats==WALK_LINES)
            else begin
                $fatal(1,"Resident cache missed");
            end

            read_instruction(line_address(1, 0));
            read_instruction(BASE_LINE);
            assert(beats==WALK_LINES+2)
            else begin
                $fatal(1,"Direct-map conflict/refill");
            end

            // An error is a completed request, never valid cache data. Retain it
            // through frontend backpressure without retrying the failed refill.
            @(negedge clk);
            fault_line = line_address(1, 0);
            inject_fault = 1;
            directed.fetch.address = line_address(1, 0, 1);
            directed.fetch.read_enable=1;
            begin
                int timeout_cycles;
                timeout_cycles=0;
                while(!directed.fetch.access_fault) begin
                    @(negedge clk);
                    #1;
                    timeout_cycles++;
                    assert(timeout_cycles<20)
                    else begin
                        $fatal(1,"Error response timed out");
                    end
                end
            end
            assert(!directed.fetch.hit && !directed.bus.instruction_read)
            else begin
                $fatal(1,"Failed refill qualified as data/retried");
            end

            repeat(4) begin
                @(negedge clk);
                #1;
                assert(directed.fetch.access_fault && !directed.fetch.hit && !directed.bus.instruction_read)
                else begin
                    $fatal(1,"Fault not retained under backpressure");
                end
            end
            directed.fetch.read_enable=0;
            #1;
            assert(!directed.fetch.access_fault)
            else begin
                $fatal(1,"Disabled fetch reported a fault");
            end

            // A disabled lookup of another line keeps the fault. Resuming the
            // failed line faults without a retry refill, though memory now succeeds.
            inject_fault=0;
            @(negedge clk);
            directed.fetch.address = BASE_LINE;
            @(negedge clk);
            directed.fetch.address = line_address(1, 0, 1);
            @(negedge clk);
            directed.fetch.read_enable=1;
            repeat(3) begin
                #1;
                assert(directed.fetch.access_fault && !directed.fetch.hit && !directed.bus.instruction_read)
                else begin
                    $fatal(1,"Disabled lookup of another line lost the fault");
                end
                @(negedge clk);
            end
            directed.fetch.read_enable=0;
            inject_fault=1;

            // Redirect away from a failed fill: no stale exception on the new PC.
            read_instruction(BASE_LINE);
            assert(!directed.fetch.access_fault)
            else begin
                $fatal(1,"Stale fault after redirect");
            end

            @(negedge clk); // Allow the new resident request to release the fault.
            inject_fault=0;
            read_instruction(line_address(1, 0, 1));
            assert(!directed.fetch.access_fault)
            else begin
                $fatal(1,"Transient fault could not be retried");
            end

            inject_fault=1;
            read_instruction(BASE_LINE);
            // Redirect while a failed refill is outstanding. Complete the old bus
            // request, but neither install its payload nor fault the replacement PC.
            @(negedge clk);
            fault_line = line_address(1, 1);
            directed.fetch.address = fault_line;
            @(negedge clk);
            directed.fetch.address = BASE_LINE;
            repeat(8) begin
                @(negedge clk);
                #1;
                assert(!directed.fetch.access_fault)
                else begin
                    $fatal(1,"Wrong-path response faulted new PC");
                end
            end
            assert(directed.fetch.hit && directed.fetch.read_data==instruction(BASE_LINE))
            else begin
                $fatal(1,"Redirected hit lost");
            end

            directed.fetch.read_enable=0;
            #1;
            assert(!directed.fetch.hit)
            else begin
                $fatal(1,"Disabled fetch qualified");
            end

            // Invalidation hides a held fault from its first cycle, then clears it:
            // the line refills after release.
            @(negedge clk);
            fault_line = line_address(1, 0);
            directed.fetch.address = fault_line;
            directed.fetch.read_enable=1;
            begin
                int cycles;
                cycles=0;
                #1;
                while(!directed.fetch.access_fault) begin
                    @(negedge clk);
                    #1;
                    cycles++;
                    assert(cycles<20)
                    else begin
                        $fatal(1,"Error response timed out");
                    end
                end
                @(negedge clk);
                directed.fetch.invalidate=1;
                cycles=0;
                #1;
                while(!directed.fetch.invalidate_done) begin
                    assert(!directed.fetch.access_fault && !directed.fetch.hit)
                    else begin
                        $fatal(1,"Invalidation presented a held fault");
                    end
                    @(negedge clk);
                    #1;
                    cycles++;
                    assert(cycles<20)
                    else begin
                        $fatal(1,"Invalidation of a held fault did not acknowledge");
                    end
                end
                assert(!directed.fetch.access_fault && !directed.fetch.hit)
                else begin
                    $fatal(1,"Invalidation acknowledged with a held fault");
                end
            end
            directed.fetch.invalidate=0;
            directed.fetch.read_enable=0;
            @(negedge clk);
            inject_fault=0;
            read_instruction(fault_line);
            directed.fetch.read_enable=0;

            // Invalidation must drain a delayed old refill, then remove its line.
            // Keep read_enable high to prove maintenance suppresses new refills.
            @(negedge clk);
            directed.fetch.address=BASE_LINE;
            directed.fetch.read_enable=1;
            @(negedge clk);
            #1;
            assert(directed.bus.instruction_read && directed.bus.instruction_wait)
            else begin
                $fatal(1,"Expected pending refill before invalidation");
            end

            directed.fetch.invalidate=1;
            begin
                int cycles;
                int before_beats;
                cycles=0;
                before_beats=beats;
                while(!directed.fetch.invalidate_done) begin
                    #1;
                    assert(!directed.fetch.hit && !directed.fetch.access_fault)
                    else begin
                        $fatal(1,"Invalidation exposed fetch completion");
                    end

                    @(negedge clk);
                    #1;
                    cycles++;
                    assert(cycles<20)
                    else begin
                        $fatal(1,"Invalidation failed to drain refill");
                    end
                end
                assert(beats==before_beats+1 && !directed.bus.instruction_read)
                else begin
                    $fatal(1,"Invalidation acknowledged before old refill completed");
                end

                repeat(3) begin
                    @(negedge clk);
                    #1;
                    assert(directed.fetch.invalidate_done && !directed.bus.instruction_read && !directed.fetch.hit)
                    else begin
                        $fatal(1,"Held invalidation restarted fetch or lost ack");
                    end
                end
                directed.fetch.invalidate=0;
                directed.fetch.read_enable=0;
                @(negedge clk);
                #1;
                assert(!directed.fetch.invalidate_done)
                else begin
                    $fatal(1,"Invalidation ack did not release");
                end

                before_beats=beats;
                read_instruction(BASE_LINE);
                assert(beats==before_beats+1)
                else begin
                    $fatal(1,"Old in-flight refill survived invalidation");
                end
            end
            // Repeated maintenance without reset must invalidate resident lines.
            @(negedge clk);
            directed.fetch.invalidate=1;
            @(negedge clk);
            #1;
            assert(directed.fetch.invalidate_done && !directed.fetch.hit)
            else begin
                $fatal(1,"Repeated invalidation did not acknowledge");
            end

            directed.fetch.invalidate=0;
            directed.fetch.read_enable=0;
            @(negedge clk);
            #1;
            assert(!directed.fetch.invalidate_done)
            else begin
                $fatal(1,"Repeated invalidate ack stuck");
            end

            read_instruction(BASE_LINE);
            // Reset cancels both an in-flight refill and a maintenance request.
            @(negedge clk);
            directed.fetch.address=line_address(1, 0);
            @(negedge clk);
            directed.fetch.invalidate=1;
            before_reset_beats = beats;
            n_rst=0;
            @(negedge clk);
            #1;
            assert(!directed.fetch.invalidate_done && !directed.bus.instruction_read)
            else begin
                $fatal(1,"Reset retained maintenance/refill state");
            end

            directed.fetch.invalidate=0;
            directed.fetch.read_enable=0;
            n_rst=1;
            read_instruction(BASE_LINE);
            assert (beats == before_reset_beats + 1)
            else begin
                $fatal(1, "Reset preserved a resident instruction line");
            end

            // An unsigned 32-bit shift sets only the top tag bit. The resulting
            // addresses differ only at bit 31, so aliasing exposes a truncated tag.
            begin
                localparam word_t TOP_TAG_BIT = 32'd1 << (TAG_W - 1);
                int before_beats;
                before_beats=beats;
                read_instruction(line_address(0, 1));
                read_instruction(line_address(TOP_TAG_BIT, 1));
                read_instruction(line_address(TOP_TAG_BIT, 1, 1));
                read_instruction(line_address(0, 1));
                assert(beats==before_beats+3)
                else begin
                    $fatal(1,"Lines 2 GiB apart aliased: %0d refills",beats-before_beats);
                end
            end

            // Redirect to a resident line at another index while a successful refill
            // waits. The refill must install only under its saved index and tag.
            begin
                int before_beats;
                int cycles;
                word_t fill_line;
                fill_line = line_address(1, 1);
                read_instruction(BASE_LINE);
                before_beats=beats;
                @(negedge clk);
                directed.fetch.address=fill_line;
                @(negedge clk);
                #1;
                assert(directed.bus.instruction_read && directed.bus.instruction_wait &&
                    directed.bus.instruction_address==fill_line)
                else begin
                    $fatal(1,"Expected a waiting refill before the redirect");
                end
                directed.fetch.address = BASE_LINE;
                cycles=0;
                while(directed.bus.instruction_read) begin
                    @(negedge clk);
                    #1;
                    cycles++;
                    assert(cycles<20)
                    else begin
                        $fatal(1,"Redirected refill did not complete");
                    end
                end
                repeat(3) begin
                    assert(directed.fetch.hit && directed.fetch.read_data==instruction(BASE_LINE) && !directed.bus.instruction_read)
                    else begin
                        $fatal(1,"Redirected refill corrupted the resident line at index 0");
                    end
                    @(negedge clk);
                    #1;
                end
                read_instruction(fill_line);
                read_instruction(line_address(1, 1, 1));
                assert(beats==before_beats+1)
                else begin
                    $fatal(1,"Redirected refill installed under the wrong line: %0d refills",
                        beats-before_beats);
                end
            end

            // A failed refill must leave no hit under its tag, even where a valid
            // line of another tag occupies the index. Leaving the failed line
            // releases its fault; fetching it again must retry the fabric.
            begin
                int before_beats;
                int cycles;
                word_t resident_line;
                word_t failing_line;
                resident_line = line_address(0, 1);
                failing_line = line_address(1, 1);
                fault_line = failing_line;
                inject_fault = 1;
                read_instruction(BASE_LINE);
                read_instruction(resident_line);
                before_beats=beats;
                @(negedge clk);
                directed.fetch.address=failing_line;
                cycles=0;
                #1;
                while(!directed.fetch.access_fault) begin
                    assert(!directed.fetch.hit)
                    else begin
                        $fatal(1,"Conflicting failed line hit before its refill");
                    end
                    @(negedge clk);
                    #1;
                    cycles++;
                    assert(cycles<20)
                    else begin
                        $fatal(1,"Conflicting refill error timed out");
                    end
                end
                read_instruction(BASE_LINE);
                @(negedge clk);
                directed.fetch.address=failing_line;
                cycles=0;
                #1;
                while(!directed.fetch.access_fault) begin
                    assert(!directed.fetch.hit)
                    else begin
                        $fatal(1,"Fetch after a failed conflicting refill hit erroneous data %x",
                            directed.fetch.read_data);
                    end
                    @(negedge clk);
                    #1;
                    cycles++;
                    assert(cycles<20)
                    else begin
                        $fatal(1,"Retried conflicting refill did not complete");
                    end
                end
                assert(beats==before_beats+2)
                else begin
                    $fatal(1,"Failed conflicting refill was not retried: %0d refills",
                        beats-before_beats);
                end
                read_instruction(resident_line);
                inject_fault=0;
                read_instruction(line_address(1, 1, 1));
            end

            // Populate the tested lines before rewriting memory. Invalidation addressed at
            // index 0 must clear all of them, so every word returns the new code.
            begin
                int before_beats;
                int cycles;
                for (int pos = 0; pos < WALK_LINES; pos++) begin
                    read_instruction(line_address(0, walk_index(pos)));
                end
                generation=32'h0a5a5a50;
                @(negedge clk);
                directed.fetch.address = BASE_LINE;
                directed.fetch.invalidate=1;
                cycles=0;
                #1;
                while(!directed.fetch.invalidate_done) begin
                    @(negedge clk);
                    #1;
                    cycles++;
                    assert(cycles<20)
                    else begin
                        $fatal(1,"Invalidation of every line did not acknowledge");
                    end
                end
                directed.fetch.invalidate=0;
                directed.fetch.read_enable=0;
                before_beats=beats;
                for (int pos = 0; pos < WALK_LINES; pos++) begin
                    read_instruction(line_address(0, walk_index(pos)));
                    read_instruction(line_address(0, walk_index(pos), 1));
                end
                assert(beats==before_beats+WALK_LINES)
                else begin
                    $fatal(1,"Invalidation left %0d lines resident",WALK_LINES-(beats-before_beats));
                end
            end
            done = 1'b1;
        end
