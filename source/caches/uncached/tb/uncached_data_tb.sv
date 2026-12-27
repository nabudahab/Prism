`timescale 1ns/1ps
`include "dcache_if.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"

// uncached_data between a bench-driven dcache_if requester and the data channel
// of cache_fabric_if, on a 10 ns clock with bench-controlled fabric waits and
// errors. Checks byte, halfword and word lane placement with same-edge
// completion, with byte and halfword loads zero-extended; consecutive identical
// stores completing twice; a request held under backpressure, where an error
// level before completion reports nothing; a fault on the held request; a
// halfword store saved under backpressure that keeps its two-lane mask; a
// store fault on a direct and a saved beat; clean and halt acknowledgment only after a saved
// beat completes, with the hart's enable already dropped; and that reset cancels
// a waiting beat, delays issue until the first edge after release and withholds
// clean and halt acknowledgment. A bench-driven peer issues SNOOP_READ for one cycle and
// SNOOP_INVALIDATE for two, with another line's address between them; snooped
// must report each, and every snooped_address it reports must lie in the
// snooped 16-byte line. A line lock whose bus lock_wait stays high for
// several cycles must keep the hart's lock_wait high, name the hart's line in
// lock_address, and stay in effect through a locked write stalled by the
// fabric. A granted lock dropped with no write, after a locked read or at
// once, must end the bus line lock and leave a later lock grantable. The
// other bus inputs are tied to zero, and the transport must
// report no request and no resident line. uncached_data_tb_direct.svh checks a
// second instance with DIRECT = 1.
// Run: make sim verification/configs/singlecycle.toml BENCH=uncached_data_tb.sv
module uncached_data_tb;
    import core_memory_pkg::*;
    logic clk = 0;
    logic n_rst = 0;
    dcache_if data();
    cache_fabric_if bus();
    coherent_bus_if coherent();
    assign coherent.shared = 1'b0;
    assign coherent.upgrade_wait = 1'b0;
    logic bus_lock_wait = 1'b0; // Bus withholds the line lock.
    assign coherent.lock_wait = bus_lock_wait;
    coherence_pkg::snoop_command_t snoop_command = coherence_pkg::SNOOP_NONE;
    logic [31:0] snoop_address = '0;
    assign coherent.snoop_command = snoop_command;
    assign coherent.snoop_address = snoop_address;
    uncached_data dut(clk, n_rst, data, bus, coherent);

    always @(posedge clk) begin
        assert (coherent.request == coherence_pkg::COHERENT_NONE &&
            coherent.snoop_response == coherence_pkg::SNOOP_MISS && coherent.snoop_line == '0)
        else begin
            $fatal(1, "Uncached transport reported a coherent request or resident line");
        end
    end
    int completions = 0;
    int earlier_completions; // completions before the current check
    int polls; // edges waited for the current condition

    always #5 clk = ~clk;

    always @(posedge clk) begin
        if (n_rst && (bus.data_read || bus.data_write) && !bus.data_wait) begin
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

    // Move the bus address after the lookup. Wait for the report to finish
    // before presenting another line so each reported address has one owner.
    task automatic snoop(input coherence_pkg::snoop_command_t command,
                         input logic [31:0] address, input int cycles);
        bit reported = 0;
        snoop_command = command;
        snoop_address = address;
        for (int edge_count = 0; edge_count <= cycles || !reported || data.snooped; edge_count++) begin
            #1;
            if (data.snooped) begin
                check(data.snooped_address[31:coherence_pkg::LINE_OFFSET_W] ==
                    address[31:coherence_pkg::LINE_OFFSET_W], "snooped_address outside the snooped line");
                reported = 1;
            end
            tick();
            if (edge_count + 1 == cycles) begin
                snoop_command = coherence_pkg::SNOOP_NONE;
                snoop_address = ~address;
            end
        end
    endtask

    // The lock, while held, names the hart's line.
    task automatic check_lock_line(input logic [31:0] address);
        check(coherent.lock_address[31:coherence_pkg::LINE_OFFSET_W] ==
            address[31:coherence_pkg::LINE_OFFSET_W], "lock_address outside the hart's locked line");
    endtask

    `include "uncached_data_tb_direct.svh"

    initial begin
        data.probe_accept = 0;
        data.probe_address = 0;
        data.read_enable = 0;
        data.write_enable = 0;
        data.address = 0;
        data.write_data = 0;
        data.size = ACCESS_WORD;
        data.lock = 1'b0;
        data.halt = 0;
        data.clean = 0;
        bus.data_wait = 0;
        bus.data_error = 0;
        bus.data_read_data = 64'h88776655_44332211;
        tick();
        n_rst = 1;
        tick();

        data.address = 32'h107;
        data.write_data = 32'hab;
        data.size = ACCESS_BYTE;
        data.write_enable = 1;
        #1;
        check(data.hit && bus.data_address == 32'h100 && bus.data_mask == 8'h80 &&
            bus.data_write_data == 64'hab00000000000000, "ready byte store formatting/latency");
        tick();
        tick();
        check(completions == 2, "consecutive identical stores must complete twice");
        data.write_enable = 0;
        data.read_enable = 1;
        data.address = 32'h102;
        data.size = ACCESS_HALF;
        #1;
        check(data.hit && data.read_data == 32'h4433 && bus.data_mask == 8'h0c, "halfword load lanes/latency");
        tick();
        data.address = 32'h104;
        data.size = ACCESS_WORD;
        #1;
        check(data.hit && data.read_data == 32'h88776655 && bus.data_mask == 8'hf0, "word load lanes/latency");
        tick();

        // Byte and halfword loads with the top bit set return zero-extended.
        data.address = 32'h107;
        data.size = ACCESS_BYTE;
        #1;
        check(data.hit && data.read_data == 32'h00000088 && bus.data_mask == 8'h80, "byte load not zero-extended");
        tick();
        data.address = 32'h106;
        data.size = ACCESS_HALF;
        #1;
        check(data.hit && data.read_data == 32'h00008877 && bus.data_mask == 8'hc0,
            "halfword load not zero-extended");
        tick();
        data.address = 32'h104;
        data.size = ACCESS_WORD;

        // data_error is defined only at a completion edge. Under backpressure an
        // error level neither faults nor completes the access, and the beat then
        // completes successfully exactly once.
        earlier_completions = completions;
        bus.data_wait = 1;
        bus.data_error = 1;
        repeat (3) begin
            #1;
            check(!data.access_fault && !data.hit, "error level during backpressure completed the access");
            check(bus.data_read && bus.data_address == 32'h100, "data request did not survive backpressure");
            tick();
        end
        bus.data_wait = 0;
        bus.data_error = 0;
        #1;
        check(data.hit && !data.access_fault && data.read_data == 32'h88776655,
            "successful completion after an error level under backpressure");
        tick();
        check(completions == earlier_completions + 1, "backpressured load must complete once");

        bus.data_wait = 1;
        tick();
        #1;
        check(bus.data_read && bus.data_address == 32'h100 && !data.hit, "data request did not survive backpressure");
        tick();
        bus.data_wait = 0;
        bus.data_error = 1;
        #1;
        check(data.access_fault && !data.hit, "held data fault missing");
        tick();
        data.read_enable = 0;
        bus.data_error = 0;
        data.clean = 1;
        #1;
        check(data.clean_done && !bus.data_read && !data.access_fault, "clean did not follow completion");
        tick();
        data.clean = 0;
        data.halt = 1;
        #1;
        check(data.flushed && !data.clean_done, "halt acknowledgement");
        tick();
        data.halt = 0;

        // A beat saved under backpressure keeps clean and halt unacknowledged
        // until the fabric completes it, after the hart has dropped its enable.
        data.read_enable = 1;
        data.address = 32'h208;
        bus.data_wait = 1;
        tick();
        data.read_enable = 0;
        data.clean = 1;
        #1;
        check(!data.clean_done && bus.data_read && bus.data_address == 32'h208,
            "clean acknowledged while a saved beat waits");
        tick();
        check(!data.clean_done && bus.data_read, "clean acknowledged while a saved beat waits");
        bus.data_wait = 0;
        #1;
        check(!data.clean_done, "clean acknowledged on the saved beat's completion edge");
        tick();
        check(data.clean_done && !bus.data_read, "clean did not follow the saved beat");
        data.clean = 0;
        data.read_enable = 1;
        bus.data_wait = 1;
        tick();
        data.read_enable = 0;
        data.halt = 1;
        #1;
        check(!data.flushed && bus.data_read, "halt acknowledged while a saved beat waits");
        bus.data_wait = 0;
        #1;
        check(!data.flushed, "halt acknowledged on the saved beat's completion edge");
        tick();
        check(data.flushed && !bus.data_read, "halt did not follow the saved beat");
        data.halt = 0;

        // A halfword store saved under backpressure selects only its two lanes
        // through completion.
        earlier_completions = completions;
        data.write_enable = 1;
        data.address = 32'h40a;
        data.size = ACCESS_HALF;
        data.write_data = 32'h0000beef;
        bus.data_wait = 1;
        repeat (3) begin
            #1;
            check(bus.data_write && !data.hit && !data.access_fault && bus.data_address == 32'h408 &&
                bus.data_mask == 8'h0c && bus.data_write_data[16 +: 16] == 16'hbeef,
                "saved halfword store changed its lanes or mask under backpressure");
            tick();
        end
        bus.data_wait = 0;
        #1;
        check(data.hit && bus.data_write && bus.data_address == 32'h408 && bus.data_mask == 8'h0c &&
            bus.data_write_data[16 +: 16] == 16'hbeef, "saved halfword store completed with another mask");
        tick();
        data.write_enable = 0;
        check(completions == earlier_completions + 1, "saved halfword store must complete once");

        // A store that completes with an error faults the hart, directly and
        // after backpressure.
        data.write_enable = 1;
        data.address = 32'h410;
        data.size = ACCESS_BYTE;
        data.write_data = 32'h5a;
        bus.data_error = 1;
        #1;
        check(bus.data_write && data.access_fault && !data.hit, "direct store fault missing");
        tick();
        bus.data_error = 0;
        bus.data_wait = 1;
        tick();
        #1;
        check(bus.data_write && !data.access_fault && !data.hit, "waiting store completed");
        bus.data_wait = 0;
        bus.data_error = 1;
        #1;
        check(data.access_fault && !data.hit, "saved store fault missing");
        tick();
        data.write_enable = 0;
        bus.data_error = 0;
        data.size = ACCESS_WORD;

        snoop(coherence_pkg::SNOOP_READ, 32'h0000_1238, 1);
        snoop(coherence_pkg::SNOOP_INVALIDATE, 32'h8765_4324, 2);

        // The bus withholds the line lock for several cycles. The hart's lock
        // stays pending until the bus grants it, and the lock covers the
        // hart's line.
        bus_lock_wait = 1;
        data.address = 32'h5a3c;
        data.size = ACCESS_WORD;
        data.lock = 1;
        repeat (4) begin
            #1;
            check(data.lock_wait, "hart lock granted while the bus withholds it");
            if (coherent.lock) begin
                check_lock_line(data.address);
            end
            tick();
        end
        #1;
        check(coherent.lock && data.lock_wait, "line lock not requested from the bus");
        check_lock_line(data.address);
        bus_lock_wait = 0;
        polls = 0;
        while (data.lock_wait) begin
            check(coherent.lock && polls < 4, "hart lock not granted after the bus granted it");
            check_lock_line(data.address);
            tick();
            polls++;
            #1;
        end

        // A locked read, then a locked write stalled by the fabric: the lock
        // stays in effect through the write's completion edge.
        data.read_enable = 1;
        #1;
        check(data.hit && coherent.lock && !data.lock_wait, "locked read");
        tick();
        data.read_enable = 0;
        data.write_enable = 1;
        data.write_data = 32'h600d_f00d;
        bus.data_wait = 1;
        repeat (3) begin
            #1;
            check(bus.data_write && !data.hit && coherent.lock && !data.lock_wait,
                "line lock released while the locked write waits");
            check_lock_line(data.address);
            tick();
        end
        bus.data_wait = 0;
        #1;
        check(data.hit && coherent.lock && !data.lock_wait, "line lock released before the locked write completed");
        check_lock_line(data.address);
        tick();
        data.write_enable = 0;
        polls = 0;
        #1;
        while (!data.lock_wait) begin
            check(coherent.lock && polls < 4, "lock_wait did not rise after the locked write");
            tick();
            polls++;
            #1;
        end
        data.lock = 0;
        polls = 0;
        #1;
        while (coherent.lock) begin
            check(polls < 4, "line lock held after the hart dropped lock");
            tick();
            polls++;
            #1;
        end

        // A failed SC: the hart acquires the lock, optionally reads the word,
        // then drops lock with no write. The line lock must end, and a later
        // lock must be granted again. Trial 0 reads first; trial 1 drops at once.
        for (int trial = 0; trial < 2; trial++) begin
            tick();
            data.address = 32'h7b40 + 32'(trial * 4);
            data.lock = 1;
            polls = 0;
            #1;
            while (data.lock_wait) begin
                check(polls < 4, "lock not granted before the cancelled SC");
                tick();
                polls++;
                #1;
            end
            check(coherent.lock, "granted lock missing from the bus");
            check_lock_line(data.address);
            if (trial == 0) begin
                data.read_enable = 1;
                #1;
                check(data.hit && coherent.lock && !data.lock_wait, "locked read before the cancelled SC");
                tick();
                data.read_enable = 0;
            end
            data.lock = 0;
            polls = 0;
            #1;
            while (coherent.lock) begin
                check(polls < 4, "line lock held after a lock with no write was dropped");
                tick();
                polls++;
                #1;
            end
            tick();
            #1;
            check(!coherent.lock, "line lock reacquired without a hart lock");
        end
        tick();
        data.address = 32'h7b80;
        data.lock = 1;
        polls = 0;
        #1;
        while (data.lock_wait) begin
            check(polls < 4, "lock not granted after a cancelled SC");
            tick();
            polls++;
            #1;
        end
        check(coherent.lock, "lock after a cancelled SC missing from the bus");
        check_lock_line(data.address);
        data.lock = 0;
        polls = 0;
        #1;
        while (coherent.lock) begin
            check(polls < 4, "line lock held after the hart dropped lock");
            tick();
            polls++;
            #1;
        end

        // Reset cancels the waiting beat.
        data.read_enable = 1;
        bus.data_wait = 1;
        tick();
        n_rst = 0;
        #1;
        check(!bus.data_read && !data.hit, "reset left a data request active");
        tick();

        // The live enable stays high across release, but issue starts only after
        // the first running edge. The saved pre-reset address is discarded.
        data.address = 32'h300;
        bus.data_wait = 0;
        n_rst = 1;
        #1;
        check(!bus.data_read && !data.hit, "data request issued before the reset-release edge");
        tick();
        check(bus.data_read && bus.data_address == 32'h300 && data.hit,
            "live data request did not resume after reset");
        tick();
        data.read_enable = 0;
        data.clean = 1;
        n_rst = 0;
        #1;
        check(!data.clean_done, "reset acknowledged clean");
        data.clean = 0;
        data.halt = 1;
        #1;
        check(!data.flushed, "reset acknowledged halt");
        wait (direct_done);
        $display("PASS uncached_data: direct completion, lanes, waits, faults, maintenance, snoops, locks, reset, DIRECT");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "Timed out");
    end
endmodule
