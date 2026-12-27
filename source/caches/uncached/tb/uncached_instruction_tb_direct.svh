// uncached_instruction with DIRECT = 1, under the terms that icache_if.vh gives the direct
// connection. Holds lookups of both words of a beat through
// fabric waits. Checks that the read passes through unchanged and unanswered while the
// fabric waits, that it completes with the addressed word on the edge with wait low, that
// an error faults it instead, that a repeated lookup of the failed line reads again, and
// that invalidation is acknowledged at once.
// Run: make sim source/caches/uncached/component.toml BENCH=uncached_instruction_tb

    bit direct_done = 1'b0;
    icache_if direct_fetch();
    cache_fabric_if direct_bus();
    uncached_instruction #(.DIRECT(1'b1)) direct_dut(clk, n_rst, direct_fetch, direct_bus);
    assign direct_bus.instruction_data = {memory_word(direct_bus.instruction_address + 4),
        memory_word(direct_bus.instruction_address)};

    initial begin : direct_stimulus
        direct_fetch.read_enable = 1'b0;
        direct_fetch.address = '0;
        direct_fetch.invalidate = 1'b0;
        direct_bus.instruction_wait = 1'b0;
        direct_bus.instruction_error = 1'b0;
        wait (n_rst);
        tick();
        for (int offset = 0; offset < 16; offset += 4) begin
            direct_fetch.read_enable = 1'b1;
            direct_fetch.address = 32'h80000240 + offset;
            direct_bus.instruction_error = 1'b1;
            // Two waiting edges, a failed completion and a second lookup that succeeds.
            for (int edges = 0; edges < 4; edges++) begin
                direct_bus.instruction_wait = edges < 2;
                direct_bus.instruction_error = edges < 3;
                #1;
                check(direct_bus.instruction_read &&
                    direct_bus.instruction_address == (direct_fetch.address & ~32'h7), "direct read");
                check(direct_fetch.hit == (edges == 3) && direct_fetch.access_fault == (edges == 2),
                    "direct completion");
                check(!direct_fetch.hit || (direct_fetch.read_data == memory_word(direct_fetch.address) &&
                    direct_fetch.read_beat == direct_bus.instruction_data), "direct word");
                tick();
            end
        end
        direct_fetch.read_enable = 1'b0;
        #1;
        check(!direct_bus.instruction_read && !direct_fetch.hit && !direct_fetch.access_fault &&
            !direct_fetch.invalidate_done, "idle direct channel");
        direct_fetch.invalidate = 1'b1;
        #1;
        check(direct_fetch.invalidate_done, "direct invalidation");
        direct_done = 1'b1;
    end
