`timescale 1ns/1ps
`include "icache_uarch_pkg.vh"
`include "icache_if.vh"
`include "cache_fabric_if.vh"

// I-cache with address-derived refill words, three-cycle waits and injected errors.
// Error beats carry inverted words, so installing one returns a wrong instruction.
// Checks resident/conflict hits, held and redirected faults, a fault kept across a
// disabled lookup of another line, invalidation that hides and clears a held fault,
// and invalidation that drains refills and acknowledges once; reset cancels
// requests and invalidates resident lines. Lines 2 GiB apart stay distinct, a
// redirected successful refill installs only its saved line, a failed refill
// over a resident conflicting line retries instead of hitting, and invalidation
// of every line exposes rewritten memory.
// Run: make sim configs/base.toml BENCH=icache_tb.sv
module icache_tb;
    import riscv_pkg::*;
    localparam int LINE_BYTES = 1 << icache_uarch_pkg::IBYT_W;
    localparam int LINES = 1 << icache_uarch_pkg::IIDX_W;
    localparam int CAPACITY = LINES * LINE_BYTES;
    localparam word_t MAINTENANCE_LINE = 2 * CAPACITY;
    logic clk=0;
    logic n_rst=0;
    always #5 clk=~clk;
    icache_if fetch();
    cache_fabric_if bus();
    icache DUT(clk,n_rst,fetch,bus);
    int age=0;
    int beats=0;
    logic inject_fault = 1;
    word_t active_address=0;
    word_t generation=0; // XORed into every memory word; a change models rewritten code
    function automatic word_t memory_word(input word_t addr, input word_t memory_generation);
        return 32'h80000000 ^ addr ^ memory_generation;
    endfunction
    function automatic word_t instruction(input word_t addr);
        return memory_word(addr, generation);
    endfunction
    assign bus.instruction_error = inject_fault && bus.instruction_address[31:28] == 4'h4;
    assign bus.instruction_wait=age<3;
    assign bus.instruction_data={memory_word(bus.instruction_address+4, generation),
        memory_word(bus.instruction_address, generation)} ^ {64{bus.instruction_error}};
    always @(posedge clk) begin
        if(!n_rst || !bus.instruction_read) begin
            age<=0;
        end
        else begin
            if(age==0) begin
                active_address<=bus.instruction_address;
            end
            else begin
                assert(bus.instruction_address==active_address)
                else begin
                    $fatal(1,"Refill address changed under wait");
                end
            end

            age<=age+1;
            if(!bus.instruction_wait) begin
                beats<=beats+1;
            end
        end
    end
    task automatic read_instruction(input word_t address);
        int count;
        @(negedge clk);
        fetch.address=address;
        fetch.read_enable=1;
        count=0;
        #1;
        while(!fetch.hit) begin
            @(negedge clk);
            #1;
            count++;
            assert(count<20)
            else begin
                $fatal(1,"I-cache timeout");
            end
        end
        assert(fetch.read_data==instruction(address))
        else begin
            $fatal(1,"I-cache word %x",address);
        end
    endtask
    initial begin
        int before_reset_beats;

        assert (LINE_BYTES == 8 && icache_uarch_pkg::IIDX_W >= 1 &&
            icache_uarch_pkg::IIDX_W <= 12 && CAPACITY % LINE_BYTES == 0)
        else begin
            $fatal(1, "I-cache fixture supports 2..4096 eight-byte lines");
        end
        assert ((CAPACITY / LINE_BYTES) % LINES == 0 && CAPACITY != 0)
        else begin
            $fatal(1, "Conflict addresses must select the same set and distinct tags");
        end
        fetch.address=0;
        fetch.read_enable=0;
        fetch.invalidate=0;
        repeat(2) begin
            @(negedge clk);
        end
        n_rst=1;
        // Adjacent words share a refill. The reverse walk covers every resident
        // line before a capacity-stride access replaces index zero.
        for(int r=0;r<CAPACITY/4;r++) begin
            read_instruction(word_t'(r*4));
        end

        assert(beats==LINES)
        else begin
            $fatal(1,"Expected one refill per line, got %0d",beats);
        end

        for(int r=CAPACITY/4-1;r>=0;r--) begin
            read_instruction(word_t'(r*4));
        end

        assert(beats==LINES)
        else begin
            $fatal(1,"Resident cache missed");
        end

        read_instruction(word_t'(CAPACITY));
        read_instruction(0);
        assert(beats==LINES+2)
        else begin
            $fatal(1,"Direct-map conflict/refill");
        end

        // An error is a completed request, never valid cache data. Retain it
        // through frontend backpressure without retrying the failed refill.
        @(negedge clk);
        fetch.address=32'h40000004;
        fetch.read_enable=1;
        begin
            int timeout_cycles;
            timeout_cycles=0;
            while(!fetch.access_fault) begin
                @(negedge clk);
                #1;
                timeout_cycles++;
                assert(timeout_cycles<20)
                else begin
                    $fatal(1,"Error response timed out");
                end
            end
        end
        assert(!fetch.hit && !bus.instruction_read)
        else begin
            $fatal(1,"Failed refill qualified as data/retried");
        end

        repeat(4) begin
            @(negedge clk);
            #1;
            assert(fetch.access_fault && !fetch.hit && !bus.instruction_read)
            else begin
                $fatal(1,"Fault not retained under backpressure");
            end
        end
        fetch.read_enable=0;
        #1;
        assert(!fetch.access_fault)
        else begin
            $fatal(1,"Disabled fetch reported a fault");
        end

        // A disabled lookup of another line keeps the fault. Resuming the
        // failed line faults without a retry refill, though memory now succeeds.
        inject_fault=0;
        @(negedge clk);
        fetch.address=0;
        @(negedge clk);
        fetch.address=32'h40000004;
        @(negedge clk);
        fetch.read_enable=1;
        repeat(3) begin
            #1;
            assert(fetch.access_fault && !fetch.hit && !bus.instruction_read)
            else begin
                $fatal(1,"Disabled lookup of another line lost the fault");
            end
            @(negedge clk);
        end
        fetch.read_enable=0;
        inject_fault=1;

        // Redirect away from a failed fill: no stale exception on the new PC.
        read_instruction(0);
        assert(!fetch.access_fault)
        else begin
            $fatal(1,"Stale fault after redirect");
        end

        @(negedge clk); // Allow the new resident request to release the fault.
        inject_fault=0;
        read_instruction(32'h40000004);
        assert(!fetch.access_fault)
        else begin
            $fatal(1,"Transient fault could not be retried");
        end

        inject_fault=1;
        read_instruction(0);
        // Redirect while a failed refill is outstanding. Complete the old bus
        // request, but neither install its payload nor fault the replacement PC.
        @(negedge clk);
        fetch.address=32'h40000008;
        @(negedge clk);
        fetch.address=0;
        repeat(8) begin
            @(negedge clk);
            #1;
            assert(!fetch.access_fault)
            else begin
                $fatal(1,"Wrong-path response faulted new PC");
            end
        end
        assert(fetch.hit && fetch.read_data==instruction(0))
        else begin
            $fatal(1,"Redirected hit lost");
        end

        fetch.read_enable=0;
        #1;
        assert(!fetch.hit)
        else begin
            $fatal(1,"Disabled fetch qualified");
        end

        // Invalidation hides a held fault from its first cycle, then clears it:
        // the line refills after release.
        @(negedge clk);
        fetch.address=32'h40000010;
        fetch.read_enable=1;
        begin
            int cycles;
            cycles=0;
            #1;
            while(!fetch.access_fault) begin
                @(negedge clk);
                #1;
                cycles++;
                assert(cycles<20)
                else begin
                    $fatal(1,"Error response timed out");
                end
            end
            @(negedge clk);
            fetch.invalidate=1;
            cycles=0;
            #1;
            while(!fetch.invalidate_done) begin
                assert(!fetch.access_fault && !fetch.hit)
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
            assert(!fetch.access_fault && !fetch.hit)
            else begin
                $fatal(1,"Invalidation acknowledged with a held fault");
            end
        end
        fetch.invalidate=0;
        fetch.read_enable=0;
        @(negedge clk);
        inject_fault=0;
        read_instruction(32'h40000010);
        fetch.read_enable=0;
        inject_fault=1;

        // Invalidation must drain a delayed old refill, then remove its line.
        // Keep read_enable high to prove maintenance suppresses new refills.
        @(negedge clk);
        fetch.address=MAINTENANCE_LINE;
        fetch.read_enable=1;
        @(negedge clk);
        #1;
        assert(bus.instruction_read && bus.instruction_wait)
        else begin
            $fatal(1,"Expected pending refill before invalidation");
        end

        fetch.invalidate=1;
        begin
            int cycles;
            int before_beats;
            cycles=0;
            before_beats=beats;
            while(!fetch.invalidate_done) begin
                #1;
                assert(!fetch.hit && !fetch.access_fault)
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
            assert(beats==before_beats+1 && !bus.instruction_read)
            else begin
                $fatal(1,"Invalidation acknowledged before old refill completed");
            end

            repeat(3) begin
                @(negedge clk);
                #1;
                assert(fetch.invalidate_done && !bus.instruction_read && !fetch.hit)
                else begin
                    $fatal(1,"Held invalidation restarted fetch or lost ack");
                end
            end
            fetch.invalidate=0;
            fetch.read_enable=0;
            @(negedge clk);
            #1;
            assert(!fetch.invalidate_done)
            else begin
                $fatal(1,"Invalidation ack did not release");
            end

            before_beats=beats;
            read_instruction(MAINTENANCE_LINE);
            assert(beats==before_beats+1)
            else begin
                $fatal(1,"Old in-flight refill survived invalidation");
            end
        end
        // Repeated maintenance without reset must invalidate resident lines.
        @(negedge clk);
        fetch.invalidate=1;
        @(negedge clk);
        #1;
        assert(fetch.invalidate_done && !fetch.hit)
        else begin
            $fatal(1,"Repeated invalidation did not acknowledge");
        end

        fetch.invalidate=0;
        fetch.read_enable=0;
        @(negedge clk);
        #1;
        assert(!fetch.invalidate_done)
        else begin
            $fatal(1,"Repeated invalidate ack stuck");
        end

        read_instruction(MAINTENANCE_LINE);
        // Reset cancels both an in-flight refill and a maintenance request.
        @(negedge clk);
        fetch.address=word_t'(3 * CAPACITY);
        @(negedge clk);
        fetch.invalidate=1;
        before_reset_beats = beats;
        n_rst=0;
        @(negedge clk);
        #1;
        assert(!fetch.invalidate_done && !bus.instruction_read)
        else begin
            $fatal(1,"Reset retained maintenance/refill state");
        end

        fetch.invalidate=0;
        fetch.read_enable=0;
        n_rst=1;
        read_instruction(MAINTENANCE_LINE);
        assert (beats == before_reset_beats + 1)
        else begin
            $fatal(1, "Reset preserved a resident instruction line");
        end

        // Addresses 2 GiB apart share every index and offset bit; bit 31 alone
        // tells their tags apart, so each must refill and return its own word.
        begin
            int before_beats;
            before_beats=beats;
            read_instruction(word_t'(LINE_BYTES));
            read_instruction(32'h80000000 | word_t'(LINE_BYTES));
            read_instruction(32'h80000000 | word_t'(LINE_BYTES + 4));
            read_instruction(word_t'(LINE_BYTES));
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
            fill_line=word_t'(CAPACITY + LINE_BYTES); // index 1, tag 1
            read_instruction(0);
            before_beats=beats;
            @(negedge clk);
            fetch.address=fill_line;
            @(negedge clk);
            #1;
            assert(bus.instruction_read && bus.instruction_wait &&
                bus.instruction_address==fill_line)
            else begin
                $fatal(1,"Expected a waiting refill before the redirect");
            end
            fetch.address=0;
            cycles=0;
            while(bus.instruction_read) begin
                @(negedge clk);
                #1;
                cycles++;
                assert(cycles<20)
                else begin
                    $fatal(1,"Redirected refill did not complete");
                end
            end
            repeat(3) begin
                assert(fetch.hit && fetch.read_data==instruction(0) && !bus.instruction_read)
                else begin
                    $fatal(1,"Redirected refill corrupted the resident line at index 0");
                end
                @(negedge clk);
                #1;
            end
            read_instruction(fill_line);
            read_instruction(fill_line + 4);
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
            resident_line=word_t'(LINE_BYTES); // index 1, tag 0
            failing_line=32'h40000000 | word_t'(LINE_BYTES); // index 1, faulting tag
            read_instruction(0);
            read_instruction(resident_line);
            before_beats=beats;
            @(negedge clk);
            fetch.address=failing_line;
            cycles=0;
            #1;
            while(!fetch.access_fault) begin
                assert(!fetch.hit)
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
            read_instruction(0);
            @(negedge clk);
            fetch.address=failing_line;
            cycles=0;
            #1;
            while(!fetch.access_fault) begin
                assert(!fetch.hit)
                else begin
                    $fatal(1,"Fetch after a failed conflicting refill hit erroneous data %x",
                        fetch.read_data);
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
            read_instruction(failing_line + 4);
            inject_fault=1;
        end

        // Rewrite memory behind every resident line. Invalidation addressed at
        // index 0 must clear all of them, so every word returns the new code.
        begin
            int before_beats;
            int cycles;
            for(int line=0;line<LINES;line++) begin
                read_instruction(word_t'(line*LINE_BYTES));
            end
            generation=32'h0a5a5a50;
            @(negedge clk);
            fetch.address=0;
            fetch.invalidate=1;
            cycles=0;
            #1;
            while(!fetch.invalidate_done) begin
                @(negedge clk);
                #1;
                cycles++;
                assert(cycles<20)
                else begin
                    $fatal(1,"Invalidation of every line did not acknowledge");
                end
            end
            fetch.invalidate=0;
            fetch.read_enable=0;
            before_beats=beats;
            for(int r=0;r<CAPACITY/4;r++) begin
                read_instruction(word_t'(r*4));
            end
            assert(beats==before_beats+LINES)
            else begin
                $fatal(1,"Invalidation left %0d lines resident",LINES-(beats-before_beats));
            end
        end
        $display("PASS: Base I-cache refill/fault handling, delayed-refill invalidation, repeated maintenance, reset, tag aliasing, redirected fills and full invalidation");
        $finish;
    end
endmodule
