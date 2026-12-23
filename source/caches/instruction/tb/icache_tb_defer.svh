// A two-way icache with four sets and two-beat lines, with defer_ready high,
// over an address-derived memory whose beats wait while the program holds
// them. Checks that two misses leave the port and a third lookup waits; that
// deferred lookups complete in the order they left, with their beats, the
// first in the cycle after its last beat; that a lookup of the arriving line in
// its last beat's cycle completes right behind the lookup that requested the
// line; and that a lookup of that line one cycle later leaves the port and
// completes two cycles after it was made.
// Run: make sim source/caches/instruction/component.toml BENCH=icache_tb

        logic done = 1'b0;
        localparam int INDEX_W = 2;
        localparam int LINE_BYTES = 16;
        localparam word_t SET_STRIDE = word_t'(1 << INDEX_W) * word_t'(LINE_BYTES);
        logic clk = 0;
        logic n_rst = 0;
        always #5 clk = !clk;
        icache_if fetch();
        cache_fabric_if bus();
        icache #(.INDEX_W(INDEX_W), .WAYS(2), .LINE_BYTES(LINE_BYTES)) DUT(clk, n_rst, fetch, bus);

        logic hold_beats = 1'b0; // memory waits while high
        int cycle = 0;
        int last_beat_cycle = -1; // cycle of the latest line's last beat
        word_t completed [$]; // addresses of completed lookups, in order
        int completed_at [$];
        word_t deferred_address [$]; // addresses that left the port, in order

        function automatic word_t memory_word(input word_t address);
            return 32'h4000_0000 ^ address;
        endfunction

        function automatic logic [63:0] memory_beat(input word_t address);
            return {memory_word((address & ~word_t'(7)) + 4), memory_word(address & ~word_t'(7))};
        endfunction

        assign bus.instruction_wait = hold_beats;
        assign bus.instruction_error = 1'b0;
        assign bus.instruction_data = memory_beat(bus.instruction_address);
        assign fetch.defer_ready = 1'b1;
        assign fetch.invalidate = 1'b0;
        // Tasks drive and sample the fetch port through these signals.
        word_t fetch_address = '0;
        logic fetch_enable = 1'b0;
        wire fetch_hit = fetch.hit;
        wire fetch_deferred = fetch.deferred;
        assign fetch.address = fetch_address;
        assign fetch.read_enable = fetch_enable;

        always @(posedge clk) begin
            cycle <= cycle + 1;
            if (n_rst && bus.instruction_read && !bus.instruction_wait &&
                    bus.instruction_address[3:0] == 4'h8) begin
                last_beat_cycle <= cycle;
            end
            if (n_rst && fetch.read_enable && fetch.deferred) begin
                deferred_address.push_back(fetch.address);
            end
            if (n_rst && fetch.completion) begin
                assert (!fetch.completion_fault && deferred_address.size() > completed.size() &&
                    fetch.completion_beat == memory_beat(deferred_address[completed.size()]))
                else begin
                    $fatal(1, "defer: completion %0d beat %h", completed.size(), fetch.completion_beat);
                end
                completed.push_back(deferred_address[completed.size()]);
                completed_at.push_back(cycle);
            end
        end

        // Presents address for one edge and returns what the cache answered.
        task automatic look(input word_t address, output logic hit, output logic deferred);
            fetch_address = address;
            fetch_enable = 1'b1;
            @(posedge clk);
            hit = fetch_hit;
            deferred = fetch_deferred;
            @(negedge clk);
            fetch_enable = 1'b0;
        endtask

        initial begin
            logic hit;
            logic deferred;
            word_t first;
            word_t second;
            word_t third;
            int lookup_cycle;
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1'b1;

            // Two misses leave the port; a third lookup waits.
            first = '0;
            second = LINE_BYTES;
            third = 2 * LINE_BYTES;
            hold_beats = 1'b1;
            look(first, hit, deferred);
            assert (!hit && deferred)
            else begin
                $fatal(1, "defer: first miss hit %b deferred %b", hit, deferred);
            end
            look(second + 4, hit, deferred);
            assert (!hit && deferred)
            else begin
                $fatal(1, "defer: second miss hit %b deferred %b", hit, deferred);
            end
            look(third, hit, deferred);
            assert (!hit && !deferred)
            else begin
                $fatal(1, "defer: a third lookup left the port with two deferred");
            end
            hold_beats = 1'b0;
            while (completed.size() < 2) begin
                @(negedge clk);
            end
            assert (completed[0] == first && completed[1] == second + 4)
            else begin
                $fatal(1, "defer: completion order %p", completed);
            end
            assert (completed_at[1] == last_beat_cycle + 1)
            else begin
                $fatal(1, "defer: second completion at %0d, its last beat at %0d", completed_at[1],
                    last_beat_cycle);
            end

            // A lookup in the cycle of the last beat of its line.
            hold_beats = 1'b1;
            first = SET_STRIDE;
            look(first, hit, deferred);
            assert (!hit && deferred)
            else begin
                $fatal(1, "defer: line miss hit %b deferred %b", hit, deferred);
            end
            hold_beats = 1'b0;
            while (!(bus.instruction_read && bus.instruction_address == first + 8)) begin
                @(negedge clk);
            end
            lookup_cycle = cycle;
            look(first + 12, hit, deferred);
            assert (!hit && deferred && last_beat_cycle == lookup_cycle)
            else begin
                $fatal(1, "defer: last-beat lookup hit %b deferred %b, last beat %0d, lookup %0d", hit, deferred,
                    last_beat_cycle, lookup_cycle);
            end
            while (completed.size() < 4) begin
                @(negedge clk);
            end
            assert (completed[2] == first && completed_at[2] == lookup_cycle + 1 &&
                completed[3] == first + 12 && completed_at[3] == lookup_cycle + 2)
            else begin
                $fatal(1, "defer: last-beat lookup completed at %0d, line's request at %0d, lookup at %0d",
                    completed_at[3], completed_at[2], lookup_cycle);
            end

            // A lookup of the line one cycle after its last beat, then one
            // more cycle later, which hits.
            first = 2 * SET_STRIDE;
            look(first, hit, deferred);
            assert (!hit && deferred)
            else begin
                $fatal(1, "defer: line miss hit %b deferred %b", hit, deferred);
            end
            while (!(bus.instruction_read && bus.instruction_address == first + 8)) begin
                @(negedge clk);
            end
            @(negedge clk);
            lookup_cycle = cycle;
            look(first + 12, hit, deferred);
            assert (!hit && deferred && last_beat_cycle == lookup_cycle - 1)
            else begin
                $fatal(1, "defer: lookup behind the last beat hit %b deferred %b, last beat %0d, lookup %0d", hit,
                    deferred, last_beat_cycle, lookup_cycle);
            end
            look(first + 8, hit, deferred);
            assert (hit && !deferred)
            else begin
                $fatal(1, "defer: lookup two cycles behind the last beat hit %b deferred %b", hit, deferred);
            end
            while (completed.size() < 6) begin
                @(negedge clk);
            end
            assert (completed[4] == first && completed_at[4] == lookup_cycle && completed[5] == first + 12 &&
                completed_at[5] == lookup_cycle + 2)
            else begin
                $fatal(1, "defer: lookup behind the last beat completed at %0d, line's request at %0d, lookup at %0d",
                    completed_at[5], completed_at[4], lookup_cycle);
            end
            done = 1'b1;
        end
