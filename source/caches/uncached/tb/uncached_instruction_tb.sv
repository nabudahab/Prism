`timescale 1ns/1ps
`include "icache_if.vh"
`include "cache_fabric_if.vh"

// uncached_instruction between a bench-driven icache_if requester and the
// instruction channel of cache_fabric_if, on a 10 ns clock with bench-controlled
// fabric waits and errors. Checks same-edge completion of ready fetches,
// including both words of one beat and the whole beat with each; a redirect
// while a beat waits, including a redirect to the same page offset on another page, whose old beat's data
// must not complete the new lookup, and a saved beat that fails after the
// redirect without faulting the redirected lookup; sticky fetch faults that a
// disabled lookup keeps and another line clears, including the next 8-byte
// beat, which issues its own read; an enabled lookup of another line whose
// beat waits clears the fault, so a redirect back to the failed line reports
// no fault while the other beat drains and then fetches it afresh; invalidation
// that drains the waiting beat and holds its acknowledgment; no read while
// fetch is disabled under fabric wait, with the next fetch as the only beat;
// that reset cancels a waiting beat, with issue resuming only after the
// first edge after release; and that a failed line held by repeated enabled
// lookups, fabric waits and a disabled gap keeps its fault without a retry
// beat until invalidation or reset clears it. uncached_instruction_tb_direct.svh
// checks a second instance with DIRECT = 1.
// Run: make sim source/caches/uncached/component.toml BENCH=uncached_instruction_tb
module uncached_instruction_tb;
    logic clk = 0;
    logic n_rst = 0;
    icache_if fetch();
    cache_fabric_if bus();
    uncached_instruction dut(clk, n_rst, fetch, bus);
    int completions = 0;
    int earlier_completions; // completions before the current check
    int polls; // edges waited for the current lookup

    always #5 clk = ~clk;

    `include "icache_tb_hit.svh"

    function automatic logic [31:0] memory_word(input logic [31:0] address);
        return 32'h80000000 ^ address;
    endfunction

    assign bus.instruction_data = {memory_word(bus.instruction_address + 4),
        memory_word(bus.instruction_address)};

    // Check the requested address independently of the outstanding fabric address.
    always @(posedge clk) begin
        if (n_rst && fetch.hit) begin
            check_instruction_hit(fetch.address, fetch.hit, fetch.access_fault,
                fetch.read_data, fetch.read_beat, memory_word(fetch.address & ~32'h7),
                memory_word((fetch.address & ~32'h7) + 4));
        end
    end

    always @(posedge clk) begin
        if (n_rst && bus.instruction_read && !bus.instruction_wait) begin
            completions++;
        end
    end

    task automatic tick;
        @(posedge clk);
        @(negedge clk);
    endtask

    task automatic check(input bit condition, input string message);
        if (!condition) begin
            $fatal(1, "%s", message);
        end
    endtask

    `include "uncached_instruction_tb_direct.svh"

    initial begin
        fetch.address = 0;
        fetch.read_enable = 0;
        fetch.invalidate = 0;
        bus.instruction_wait = 0;
        bus.instruction_error = 0;
        tick();
        n_rst = 1;
        tick();

        // Each ready lookup completes on its first edge, including the two
        // words in one beat and consecutive requests for the same beat.
        fetch.read_enable = 1;
        #1;
        check(fetch.hit && fetch.read_data == memory_word(fetch.address), "first fetch adds a cycle");
        tick();
        fetch.address = 4;
        #1;
        check(fetch.hit && fetch.read_data == memory_word(fetch.address), "second word adds a cycle");
        tick();
        check(completions == 2, "ready fetch completion count");

        // A waiting beat completes for its original word or a redirect
        // to the other word of the same beat.
        for (int redirect = 0; redirect < 2; redirect++) begin
            fetch.address = 32'h10;
            bus.instruction_wait = 1;
            tick();
            if (redirect != 0) begin
                fetch.address = 32'h14;
            end
            #1;
            check(!fetch.hit && !fetch.access_fault, "waiting fetch completed early");
            bus.instruction_wait = 0;
            #1;
            check(fetch.hit && bus.instruction_address == 32'h10, "waiting beat did not complete");
            tick();
        end

        // A redirected lookup waits for the saved beat, whose response cannot
        // complete the new line. The new request follows on the next cycle.
        fetch.address = 32'h20;
        bus.instruction_wait = 1;
        tick();
        fetch.address = 32'h40;
        #1;
        check(bus.instruction_read && bus.instruction_address == 32'h20 && !fetch.hit, "redirect changed a waiting beat");
        tick();
        bus.instruction_wait = 0;
        #1;
        check(!fetch.hit && !fetch.access_fault, "old response completed a redirected fetch");
        tick();
        #1;
        check(bus.instruction_address == 32'h40 && fetch.hit, "redirected fetch adds a cycle");
        tick();

        // A redirect to the same page offset on another page: the old beat's
        // response must not complete the new lookup, which hits only with its
        // own beat's data.
        fetch.address = 32'h0000_1024;
        bus.instruction_wait = 1;
        tick();
        fetch.address = 32'h0000_2024;
        #1;
        check(bus.instruction_read && bus.instruction_address == 32'h1020 && !fetch.hit && !fetch.access_fault,
            "cross-page redirect changed a waiting beat");
        tick();
        bus.instruction_wait = 0;
        polls = 0;
        #1;
        while (!(bus.instruction_read && bus.instruction_address == 32'h2020)) begin
            check(!fetch.hit && !fetch.access_fault && polls < 4,
                "old page's beat completed a lookup redirected to the same offset");
            tick();
            polls++;
            #1;
        end
        #1;
        check(fetch.hit && !fetch.access_fault && fetch.read_data == memory_word(fetch.address),
            "redirected fetch did not complete with its own beat");
        tick();

        // The saved beat fails after the redirect. Its error belongs to the old
        // line: the redirected lookup neither faults now nor inherits the fault.
        fetch.address = 32'h1a0;
        bus.instruction_wait = 1;
        tick();
        fetch.address = 32'h1c0;
        #1;
        check(bus.instruction_address == 32'h1a0 && !fetch.hit && !fetch.access_fault,
            "redirect changed a waiting beat");
        tick();
        bus.instruction_wait = 0;
        bus.instruction_error = 1;
        #1;
        check(!fetch.hit && !fetch.access_fault, "old beat's error faulted a redirected fetch");
        tick();
        bus.instruction_error = 0;
        #1;
        check(bus.instruction_read && bus.instruction_address == 32'h1c0 && fetch.hit && !fetch.access_fault,
            "redirected fetch inherited the old beat's fault");
        tick();

        fetch.address = 32'h60;
        bus.instruction_error = 1;
        #1;
        check(fetch.access_fault && !fetch.hit, "direct fetch error missing");
        tick();
        bus.instruction_error = 0;
        fetch.address = 32'h64;
        #1;
        check(fetch.access_fault && !bus.instruction_read, "failed beat was retried");
        fetch.read_enable = 0;
        #1;
        check(!fetch.access_fault && !fetch.hit, "disabled fetch reports a completion");
        tick();
        fetch.read_enable = 1;
        #1;
        check(fetch.access_fault, "disabled lookup lost its fault");

        // The next 8-byte beat is another line: it issues its own read and
        // completes, and the failed line keeps its fault.
        fetch.address = 32'h68;
        #1;
        check(bus.instruction_read && bus.instruction_address == 32'h68 && fetch.hit && !fetch.access_fault,
            "fault on a beat suppressed the next beat's fetch");
        tick();
        fetch.address = 32'h60;
        bus.instruction_error = 1;
        #1;
        check(fetch.access_fault && !fetch.hit, "direct fetch error missing");
        tick();
        bus.instruction_error = 0;
        fetch.address = 32'h80;
        #1;
        check(fetch.hit && !fetch.access_fault, "different line retained old fault");
        tick();

        // Line A fails. The enabled lookup of line B clears A's fault even
        // though B's beat waits. Redirecting back to A then reports no fault:
        // B's saved beat drains, without completing A, and A issues a fresh
        // beat that completes with A's data.
        fetch.address = 32'h3a0;
        bus.instruction_error = 1;
        #1;
        check(fetch.access_fault && !fetch.hit, "fetch error for line A missing");
        tick();
        bus.instruction_error = 0;
        earlier_completions = completions;
        fetch.address = 32'h3c0;
        bus.instruction_wait = 1;
        #1;
        check(bus.instruction_read && bus.instruction_address == 32'h3c0 && !fetch.hit && !fetch.access_fault,
            "lookup of line B did not issue while A was faulted");
        tick();
        fetch.address = 32'h3a0;
        #1;
        check(!fetch.access_fault && !fetch.hit && bus.instruction_address == 32'h3c0,
            "redirect to A presented A's cleared fault or abandoned B's waiting beat");
        tick();
        bus.instruction_wait = 0;
        polls = 0;
        #1;
        while (!(bus.instruction_read && bus.instruction_address == 32'h3a0)) begin
            check(!fetch.access_fault && !fetch.hit && polls < 4,
                "redirect to A faulted or completed with B's beat");
            tick();
            polls++;
            #1;
        end
        #1;
        check(fetch.hit && !fetch.access_fault && fetch.read_data == memory_word(fetch.address),
            "fresh beat for A did not complete with A's data");
        tick();
        check(completions == earlier_completions + 2, "B's drain and A's fresh beat must each complete once");
        fetch.address = 32'h80;

        bus.instruction_wait = 1;
        tick();
        fetch.invalidate = 1;
        #1;
        check(bus.instruction_read && !fetch.hit && !fetch.invalidate_done, "invalidation discarded a waiting beat");
        bus.instruction_wait = 0;
        tick();
        #1;
        check(!bus.instruction_read && !fetch.invalidate_done, "invalidation completed before drain");
        tick();
        #1;
        check(fetch.invalidate_done && !fetch.hit, "invalidation did not acknowledge");
        tick();
        check(fetch.invalidate_done, "invalidation acknowledgement did not hold");
        fetch.invalidate = 0;
        fetch.read_enable = 0;
        tick();
        check(!fetch.invalidate_done, "invalidation acknowledgement did not release");

        // A fabric wait while fetch is disabled originates no read. A later
        // fetch then issues its own line and completes as the only beat.
        earlier_completions = completions;
        fetch.address = 32'h100;
        bus.instruction_wait = 1;
        repeat (3) begin
            #1;
            check(!bus.instruction_read, "disabled fetch issued a read under fabric wait");
            tick();
        end
        bus.instruction_wait = 0;
        #1;
        check(!bus.instruction_read, "disabled fetch issued a read after fabric wait");
        tick();
        check(completions == earlier_completions, "disabled fetch completed a beat");
        fetch.address = 32'h108;
        fetch.read_enable = 1;
        polls = 0;
        #1;
        while (!fetch.hit) begin
            check(!fetch.access_fault && polls < 8, "fetch after a disabled wait did not complete");
            tick();
            polls++;
            #1;
        end
        check(bus.instruction_address[31:3] == fetch.address[31:3] && fetch.read_data == memory_word(fetch.address),
            "fetch after a disabled wait returned another beat");
        tick();
        check(completions == earlier_completions + 1, "fetch after a disabled wait completed an extra beat");
        fetch.read_enable = 0;
        tick();

        // Reset cancels the waiting beat.
        fetch.read_enable = 1;
        bus.instruction_wait = 1;
        tick();
        n_rst = 0;
        #1;
        check(!bus.instruction_read && !fetch.hit, "reset left a fetch active");
        tick();

        // The live enable stays high across release, but issue starts only after
        // the first running edge. The saved pre-reset address is discarded.
        fetch.address = 32'h200;
        bus.instruction_wait = 0;
        n_rst = 1;
        #1;
        check(!bus.instruction_read && !fetch.hit, "fetch issued before the reset-release edge");
        tick();
        check(bus.instruction_read && bus.instruction_address == 32'h200 && fetch.hit,
            "live fetch did not resume after reset");
        tick();

        // A failed line stays faulted while the requester keeps looking it up:
        // alternating its two words across edges, under fabric wait and after a
        // disabled gap. No retry beat issues for it.
        fetch.address = 32'h300;
        bus.instruction_error = 1;
        #1;
        check(fetch.access_fault && !fetch.hit, "fetch error for the held line missing");
        tick();
        bus.instruction_error = 0;
        earlier_completions = completions;
        for (int lookup = 0; lookup < 8; lookup++) begin
            fetch.address = lookup[0] ? 32'h304 : 32'h300;
            bus.instruction_wait = lookup[1];
            #1;
            check(fetch.access_fault && !fetch.hit && !bus.instruction_read,
                $sformatf("held failed line lost its fault or retried at lookup %0d", lookup));
            tick();
        end
        bus.instruction_wait = 0;
        fetch.read_enable = 0;
        tick();
        tick();
        fetch.read_enable = 1;
        repeat (2) begin
            #1;
            check(fetch.access_fault && !fetch.hit && !bus.instruction_read,
                "failed line lost its fault after a disabled gap");
            tick();
        end
        check(completions == earlier_completions, "held failed line completed a beat");

        // Invalidation clears the fault; the same line then issues a fresh beat.
        fetch.invalidate = 1;
        polls = 0;
        #1;
        while (!fetch.invalidate_done) begin
            check(!fetch.access_fault && !fetch.hit && !bus.instruction_read && polls < 4,
                "invalidation of a faulted line did not acknowledge cleanly");
            tick();
            polls++;
            #1;
        end
        fetch.invalidate = 0;
        fetch.read_enable = 0;
        tick();
        fetch.read_enable = 1;
        #1;
        check(bus.instruction_read && bus.instruction_address == 32'h300 && fetch.hit && !fetch.access_fault,
            "invalidation did not clear the failed line");
        tick();

        // Reset clears the fault; the same line issues after the first running edge.
        fetch.address = 32'h308;
        bus.instruction_error = 1;
        tick();
        bus.instruction_error = 0;
        repeat (2) begin
            #1;
            check(fetch.access_fault && !bus.instruction_read, "failed line lost its fault before reset");
            tick();
        end
        n_rst = 0;
        tick();
        n_rst = 1;
        #1;
        check(!fetch.access_fault && !bus.instruction_read, "fault or fetch before the reset-release edge");
        tick();
        check(bus.instruction_read && bus.instruction_address == 32'h308 && fetch.hit && !fetch.access_fault,
            "reset did not clear the failed line");
        wait (direct_done);
        $display("PASS uncached_instruction: direct completion, waits, redirects, faults, invalidation, reset, DIRECT");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "Timed out");
    end
endmodule
