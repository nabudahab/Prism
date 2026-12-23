`timescale 1ns/1ps
`include "nonblocking_data_if.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "memory_map_pkg.vh"
`include "dcache_uarch_pkg.vh"

// A two-ID requester drives the cache against a paused fabric. The bench
// controls every response beat and checks bypass, coalescing, a load behind a
// posted store that waits for ownership of its line, a store whose line a
// peer's fabric loses while it waits for ownership, a refill that fails as the
// line ahead of it installs, a load behind a store to its shared line, a store
// that meets the install of a clean line, full slots,
// subword stores, fault fanout, posted losses, uncached IO, reset and, with
// three or more sets, the request behind the port: a hit beside a missing
// request behind it takes both, the miss under the hit's id, and a miss beside
// a hit behind it answers the hit at once, where a byte store changes only its
// byte of its own line. With two ways and two write
// buffers, two dirty victims of one set wait while a second miss holds the
// fabric: requests pause in the install cycle that takes the last buffer and,
// if one waited in it, in the cycle after, and the victims return to memory in
// eviction order. A clean victim's eviction notice leaves its buffer once,
// without a fabric write. A store and a posted store that meet the install of
// their line complete at once; a load is answered three cycles later while
// younger requests hit, also when the next refill fails. A load that arrives a
// cycle later hits. With one write buffer, a request that meets an install waits
// for one cycle and then hits. With LRU, two hits in one set from a pair, the higher way on
// the port and the lower behind it, leave the lower way older, so the next miss
// in the set evicts it.
// Run: make sim source/caches/nonblocking_data/component.toml BENCH=nonblocking_cache_tb
module nonblocking_cache_tb;
    import riscv_pkg::*;
    import core_memory_pkg::*;
    import memory_bus_pkg::*;
    import coherence_pkg::*;
    import dcache_uarch_pkg::*;

    localparam word_t A = memory_map_pkg::RAM_BASE;
    localparam word_t B = A + DLINE_BYTES;
    localparam word_t C = A + 2 * DLINE_BYTES;
    localparam word_t D = A + 3 * DLINE_BYTES;
    localparam word_t IO = memory_map_pkg::MMIO_BASE;
    localparam word_t PATTERN = 32'h7654_3210;
    logic clk = 0;
    logic n_rst = 0;
    logic capture_miss;
    nonblocking_data_if port();
    cache_fabric_if bus();
    coherent_bus_if peer();

    nonblocking_cache dut(clk, n_rst, port, bus, peer, capture_miss);
    always #5 begin
        clk = !clk;
    end

    // Tasks start and end on falling edges. A response can coincide with
    // acceptance and must remain distinguishable from a later miss result.
    task automatic submit(input word_t address, input bit id, input bit write,
        input word_t data, input bit immediate, input bit posted = 0,
        input access_size_t size = ACCESS_WORD);
        port.valid = 1;
        port.address = address;
        port.id = id;
        port.write = write;
        port.write_data = data;
        port.size = size;
        port.posted = posted;
        do begin
            @(posedge clk);
        end while (!port.ready);
        assert (port.hit == immediate && !port.hit_fault && (!immediate || write || port.hit_data == data))
        else begin
            $fatal(1, "Address %h expected hit=%b data=%h, got %b %h", address, immediate, data, port.hit,
                port.hit_data);
        end
        @(negedge clk);
        port.valid = 0;
        port.posted = 0;
    endtask

    // A load on the port with an access to another line behind it. With
    // port_hits, the port's load returns data and the one behind it misses
    // under id; otherwise the one behind completes and the port's load misses.
    // The access behind is a load that returns data or, with behind_write, a
    // store of data's low byte.
    task automatic pair(input word_t address, input bit id, input word_t behind_address, input bit port_hits,
        input word_t data, input bit behind_write = 0);
        port.valid = 1;
        port.address = address;
        port.id = id;
        port.write = 0;
        port.size = ACCESS_WORD;
        port.behind = 1;
        port.behind_address = behind_address;
        port.behind_write = behind_write;
        port.behind_write_data = data;
        port.behind_size = behind_write ? ACCESS_BYTE : ACCESS_WORD;
        @(posedge clk);
        assert (port.ready && port.hit == port_hits && port.behind_queued == port_hits &&
            port.behind_hit == !port_hits &&
            (behind_write || (port_hits ? port.hit_data : port.behind_data) == data))
        else begin
            $fatal(1, "Pair %h behind %h: hit %b queued %b behind hit %b data %h %h", address, behind_address,
                port.hit, port.behind_queued, port.behind_hit, port.hit_data, port.behind_data);
        end
        @(negedge clk);
        port.valid = 0;
        port.behind = 0;
        port.behind_write = 0;
    endtask

    task automatic reply(input bit id, input word_t data, input bit fault = 0, input bit write = 0);
        @(posedge clk);
        assert (port.response && port.response_id == id && port.response_fault == fault &&
            (fault || write || port.response_data == data))
        else begin
            $fatal(1, "Expected id=%b data=%h fault=%b, got valid=%b id=%b data=%h fault=%b",
                id, data, fault, port.response, port.response_id, port.response_data, port.response_fault);
        end
        @(negedge clk);
    endtask

    // overlap allows the previous miss's response on the first beat.
    task automatic refill(input word_t address, input bit exclusive, input bit fail = 0, input bit overlap = 0);
        while (!bus.data_read) begin
            @(negedge clk);
        end
        for (int beat = 0; beat < LINE_BEATS; beat++) begin
            bus.data_wait = 0;
            bus.data_read_data = {PATTERN + 32'd4, PATTERN};
            bus.data_error = fail && beat == LINE_BEATS - 1;
            @(posedge clk);
            assert (bus.data_read && !bus.data_write && bus.data_address == address + 8 * beat &&
                peer.request == (exclusive ? COHERENT_READ_EXCLUSIVE : COHERENT_READ) &&
                (!port.response || (overlap && beat == 0)))
            else begin
                $fatal(1, "Refill %h beat %0d got address %h request %s", address, beat,
                    bus.data_address, peer.request.name());
            end
            @(negedge clk);
        end
        bus.data_wait = 1;
        bus.data_error = 0;
    endtask

    task automatic reset_cache();
        n_rst = 0;
        port.valid = 0;
        port.clean = 0;
        port.halt = 0;
        port.lock = 0;
        port.posted = 0;
        port.write = 0;
        port.address = A;
        port.write_data = 0;
        port.size = ACCESS_WORD;
        port.id = 0;
        port.behind = 0;
        port.behind_write = 0;
        port.behind_address = A;
        port.behind_size = ACCESS_WORD;
        port.behind_write_data = 0;
        bus.data_wait = 1;
        bus.data_error = 0;
        bus.data_read_data = 0;
        peer.snoop_command = SNOOP_NONE;
        peer.snoop_address = 0;
        peer.shared = 0;
        peer.lock_wait = 0;
        peer.upgrade_wait = 0;
        repeat (2) begin
            @(negedge clk);
        end
        assert (!port.response && !bus.data_read && !bus.data_write && peer.request == COHERENT_NONE)
        else begin
            $fatal(1, "Reset left a transaction active");
        end
        n_rst = 1;
    endtask

    logic watching = 0;
    int install_ready [$]; // port.ready in each install cycle while watching
    int notices; // notices sent while watching
    int writes; // fabric write beats while watching
    always @(posedge clk) begin
        if (watching && dut.installing) begin
            install_ready.push_back(int'(port.ready));
        end
        if (watching && dut.notice_sent) begin
            notices++;
        end
        if (watching && bus.data_write) begin
            writes++;
        end
    end

    // Two dirty victims of one set take both write buffers. waits holds a
    // request at the port while the second one leaves the cache.
    task automatic last_buffer(input bit waits);
        reset_cache();
        install_ready.delete();
        for (int tag = 0; tag < 2; tag++) begin
            submit(A + tag * NUM_SETS * DLINE_BYTES, 0, 1, PATTERN, 0);
            refill(A + tag * NUM_SETS * DLINE_BYTES, 1);
            reply(0, 0, 0, 1);
        end
        submit(B, 0, 0, 0, 0);
        refill(B, 0);
        reply(0, PATTERN);
        submit(A + 2 * NUM_SETS * DLINE_BYTES, 0, 0, 0, 0);
        submit(A + 3 * NUM_SETS * DLINE_BYTES, 1, 0, 0, 0);
        port.valid = waits;
        port.address = B;
        port.id = 0;
        port.write = 0;
        watching = 1;
        refill(A + 2 * NUM_SETS * DLINE_BYTES, 0);
        refill(A + 3 * NUM_SETS * DLINE_BYTES, 0, 0, 1);
        // The fill installs in the cycle after its last beat.
        for (int cycle = 0; cycle < 3; cycle++) begin
            assert (port.ready == (cycle == 2 || (cycle == 1 && !waits)))
            else begin
                $fatal(1, "Last write buffer, request waiting %b: ready %b %0d cycles after the last beat", waits,
                    port.ready, cycle + 1);
            end
            @(negedge clk);
        end
        watching = 0;
        assert (install_ready.size() == 2 && install_ready[1] == 0)
        else begin
            $fatal(1, "Last write buffer: ready %p at the installs", install_ready);
        end
        port.valid = 0;
        for (int victim = 0; victim < 2; victim++) begin
            for (int beat = 0; beat < LINE_BEATS; beat++) begin
                bus.data_wait = 0;
                @(posedge clk);
                assert (bus.data_write && bus.data_address == A + victim * NUM_SETS * DLINE_BYTES + 8 * beat)
                else begin
                    $fatal(1, "Write-back %0d beat %0d at %h", victim, beat, bus.data_address);
                end
                @(negedge clk);
            end
        end
        bus.data_wait = 1;
    endtask

    // A request for A + 4 meets the install of A. In the next cycles a load of
    // the same word hits and, with fails, a load of B misses and its refill fails.
    task automatic join_install(input bit write, input bit posted, input bit fails);
        word_t data;
        data = write ? 32'h89ab_cdef : PATTERN + 32'd4;
        reset_cache();
        submit(A, 0, write, 32'h1234_5678, 0);
        refill(A, write);
        port.valid = 1;
        port.address = A + 4;
        port.id = 1;
        port.write = write;
        port.write_data = data;
        port.posted = posted;
        for (int cycle = 0; cycle < 5; cycle++) begin
            @(posedge clk);
            if (cycle < 2) begin
                assert (port.ready && port.hit == ((cycle == 1 && !fails) || (cycle == 0 && write && !posted)) &&
                    (!port.hit || cycle == 0 || port.hit_data == data))
                else begin
                    $fatal(1, "Joined install, cycle %0d: ready %b hit %b data %h", cycle, port.ready, port.hit,
                        port.hit_data);
                end
            end
            // The failed refill moves the joined response a cycle forward and follows it.
            assert (port.response == (cycle == 0 || (!write && cycle == (fails ? 2 : 3)) || (fails && cycle == 3)) &&
                (!port.response || (port.response_id == (cycle == (fails ? 2 : 3)) &&
                port.response_fault == (fails && cycle == 3) &&
                (write || cycle == 0 || port.response_fault || port.response_data == data))))
            else begin
                $fatal(1, "Joined install, cycle %0d: response %b id %b fault %b data %h", cycle, port.response,
                    port.response_id, port.response_fault, port.response_data);
            end
            @(negedge clk);
            port.valid = cycle == 0;
            port.address = fails ? B : A + 4;
            port.id = 0;
            port.write = 0;
            port.posted = 0;
            bus.data_wait = !(fails && cycle == 1);
            bus.data_error = fails && cycle == 1;
        end
        submit(A + 4, 0, 0, data, 1);
    endtask

    // A peer's read takes modified A, and a store to A waits for ownership.
    // The peer's fabric then reports that A failed to reach memory. The
    // ownership request ends within the next cycle, so a peer may modify its
    // own copy, and the store refills the line.
    task automatic failed_supply();
        reset_cache();
        submit(A, 0, 1, 32'h1234_5678, 0);
        refill(A, 1);
        reply(0, 0, 0, 1);
        peer.snoop_command = SNOOP_READ;
        peer.snoop_address = A;
        do begin
            @(negedge clk);
        end while (peer.snoop_response == SNOOP_PENDING);
        assert (peer.snoop_response == SNOOP_DIRTY && peer.snoop_line[0][31:0] == 32'h1234_5678)
        else begin
            $fatal(1, "Peer read of a modified line: %s %h", peer.snoop_response.name(), peer.snoop_line[0]);
        end
        peer.snoop_command = SNOOP_NONE;
        @(negedge clk);
        peer.upgrade_wait = 1;
        submit(A + 4, 1, 1, 32'h89ab_cdef, 0);
        while (peer.request != COHERENT_UPGRADE) begin
            @(negedge clk);
        end
        peer.snoop_command = SNOOP_WRITE_FAILED;
        @(negedge clk);
        peer.snoop_command = SNOOP_NONE;
        @(negedge clk);
        assert (peer.request != COHERENT_UPGRADE && port.writeback_failed && port.writeback_failed_line == A)
        else begin
            $fatal(1, "Line lost under an ownership request: request %s, loss %b at %h", peer.request.name(),
                port.writeback_failed, port.writeback_failed_line);
        end
        refill(A, 1);
        reply(1, 0, 0, 1);
        submit(A, 0, 0, PATTERN, 1);
        submit(A + 4, 0, 0, 32'h89ab_cdef, 1);
    endtask

    // The refill of B starts as A's line installs, and its first beat fails.
    // B is a posted store when posted_second is high and A when it is low; the
    // other request is a load. Only the load gets a response and only a lost
    // store is reported.
    task automatic early_failure(input bit posted_second);
        reset_cache();
        submit(A, 0, !posted_second, 32'h1234_5678, 0, !posted_second);
        submit(B, 1, posted_second, 32'h89ab_cdef, 0, posted_second);
        refill(A, !posted_second);
        bus.data_wait = 0;
        bus.data_error = 1;
        @(posedge clk);
        assert (port.response == posted_second && (!port.response || (port.response_id == 0 &&
            !port.response_fault && port.response_data == PATTERN)))
        else begin
            $fatal(1, "Install of A: response %b id %b fault %b data %h", port.response, port.response_id,
                port.response_fault, port.response_data);
        end
        while (!bus.data_read) begin
            @(posedge clk);
        end
        assert (bus.data_address == B)
        else begin
            $fatal(1, "Refill of %h after A", bus.data_address);
        end
        @(negedge clk);
        bus.data_wait = 1;
        bus.data_error = 0;
        assert (port.writeback_failed == posted_second && (!posted_second || port.writeback_failed_line == B))
        else begin
            $fatal(1, "Early failure of a refill for a %s: loss %b at %h", posted_second ? "posted store" : "load",
                port.writeback_failed, port.writeback_failed_line);
        end
        if (!posted_second) begin
            reply(1, 0, 1);
        end
        submit(A, 0, 0, posted_second ? PATTERN : 32'h1234_5678, 1);
    endtask

    // A store to shared A on the port and a load of A behind it: the load waits
    // and returns the stored data.
    task automatic load_behind_store();
        reset_cache();
        peer.shared = 1;
        submit(A, 0, 0, 0, 0);
        refill(A, 0);
        reply(0, PATTERN);
        peer.upgrade_wait = 1;
        port.behind = 1;
        port.behind_address = A;
        port.valid = 1;
        port.address = A;
        port.id = 0;
        port.write = 1;
        port.write_data = 32'h1234_5678;
        @(posedge clk);
        assert (port.ready && !port.hit && !port.behind_hit && !port.behind_queued)
        else begin
            $fatal(1, "Load behind a store that needs ownership: ready %b hit %b, load hit %b data %h", port.ready,
                port.hit, port.behind_hit, port.behind_data);
        end
        @(negedge clk);
        port.valid = 0;
        port.behind = 0;
        while (peer.request != COHERENT_UPGRADE) begin
            @(negedge clk);
        end
        peer.upgrade_wait = 0;
        @(negedge clk);
        reply(0, 0, 0, 1);
        submit(A, 1, 0, 32'h1234_5678, 1);
    endtask

    // A store meets the install of a clean line that no peer holds. MESI
    // installs it EXCLUSIVE, so the store completes there; MSI installs it
    // SHARED, and the store asks for ownership.
    task automatic store_clean_install();
        reset_cache();
        submit(A, 0, 0, 0, 0);
        refill(A, 0);
        port.valid = 1;
        port.address = A + 4;
        port.id = 1;
        port.write = 1;
        port.write_data = 32'h1234_5678;
        @(posedge clk);
        assert (port.response && port.response_id == 0 &&
            port.ready == (COHERENCE_PROTOCOL == MESI && WRITE_BUFFERS > 1))
        else begin
            $fatal(1, "Store at the install of a clean line: ready %b", port.ready);
        end
        if (!port.ready) begin
            @(posedge clk);
            assert (port.ready && port.hit == (COHERENCE_PROTOCOL == MESI))
            else begin
                $fatal(1, "Store after the install of a clean line: ready %b hit %b", port.ready, port.hit);
            end
        end
        @(negedge clk);
        port.valid = 0;
        port.write = 0;
        if (COHERENCE_PROTOCOL == MSI) begin
            @(negedge clk);
            assert (peer.request == COHERENT_UPGRADE)
            else begin
                $fatal(1, "Store to a SHARED line made request %s", peer.request.name());
            end
            @(negedge clk);
            reply(1, 0, 0, 1);
        end
        submit(A + 4, 0, 0, 32'h1234_5678, 1);
    endtask

    // A load joins the install of A and a load of B misses in the next cycle.
    // With one-beat lines, B's refill can end before the joined response is due.
    task automatic join_then_miss();
        reset_cache();
        submit(A, 0, 0, 0, 0);
        refill(A, 0);
        submit(A + 4, 1, 0, 0, 0);
        submit(B, 0, 0, 0, 0);
        bus.data_wait = 0;
        for (int count = 0; count < 2; count++) begin
            do begin
                @(posedge clk);
            end while (!port.response);
            assert (port.response_id == (count == 0) && !port.response_fault &&
                port.response_data == (count == 0 ? PATTERN + 32'd4 : PATTERN))
            else begin
                $fatal(1, "Response %0d after a joined load: id %b data %h", count, port.response_id,
                    port.response_data);
            end
            @(negedge clk);
        end
        bus.data_wait = 1;
    endtask

    initial begin
        word_t other;
        reset_cache();
        // Warm a writable line. A second tag in the same set uses a free
        // way when the geometry and installed memory permit it.
        other = B;
        if (DWAYS > 1 && longint'(NUM_SETS) * DLINE_BYTES < longint'(`PRISM_RAM_BYTES)) begin
            other = A + NUM_SETS * DLINE_BYTES;
        end
        submit(A, 0, 1, PATTERN, 0);
        refill(A, 1);
        reply(0, 0, 0, 1);
        submit(other, 0, 0, 0, 0);
        submit(A, 1, 0, PATTERN, 1);
        submit(A + 1, 1, 1, 32'hfe, 1, 0, ACCESS_BYTE);
        submit(A, 1, 0, 32'h7654_fe10, 1);
        submit(A + 2, 1, 0, 32'h7654, 1, 0, ACCESS_HALF);
        refill(other, 0);
        reply(0, PATTERN);

        reset_cache();
        submit(A, 0, 1, PATTERN, 0);
        refill(A, 1);
        reply(0, 0, 0, 1);
        submit(B, 0, 1, 32'h1234, 0, 1);
        submit(A, 1, 1, 32'hacdc, 1, 0, ACCESS_HALF);
        submit(A, 1, 0, 32'h7654_acdc, 1);
        // The younger load sees the posted store and consumes no second refill.
        submit(B, 1, 0, 0, 0);
        refill(B, 1);
        @(negedge clk);
        reply(1, 32'h1234);

        reset_cache();
        submit(A, 0, 0, 0, 0);
        submit(B, 1, 0, 0, 0);
        repeat (3) begin
            @(posedge clk);
            assert (!port.ready && !port.response && bus.data_read && bus.data_address == A)
            else begin
                $fatal(1, "Full slots changed the held request");
            end
        end
        @(negedge clk);
        refill(A, 0);
        reply(0, PATTERN);
        refill(B, 0);
        reply(1, PATTERN);

        // A posted store to a shared line waits for ownership. A load of its
        // word waits behind it and returns the stored data.
        reset_cache();
        peer.shared = 1;
        submit(A, 0, 0, 0, 0);
        refill(A, 0);
        reply(0, PATTERN);
        peer.upgrade_wait = 1;
        submit(A, 0, 1, 32'h1234, 0, 1);
        @(negedge clk);
        submit(A, 1, 0, 0, 0);
        repeat (2) begin
            @(posedge clk);
            assert (peer.request == COHERENT_UPGRADE && !port.response)
            else begin
                $fatal(1, "Load behind an upgrade: request %s response %b", peer.request.name(), port.response);
            end
        end
        @(negedge clk);
        peer.upgrade_wait = 0;
        @(negedge clk);
        @(negedge clk);
        reply(1, 32'h1234);

        failed_supply();
        early_failure(1'b0);
        early_failure(1'b1);
        load_behind_store();
        store_clean_install();
        if (WRITE_BUFFERS >= 2) begin
            join_then_miss();
        end

        reset_cache();
        submit(C, 1, 0, 0, 0);
        submit(C + 4, 0, 0, 0, 0);
        refill(C, 0, 1);
        reply(1, 0, 1);
        reply(0, 0, 1);
        submit(C, 1, 0, 0, 0);
        refill(C, 0);
        reply(1, PATTERN);

        reset_cache();
        submit(B, 1, 1, PATTERN, 0, 1);
        refill(B, 1, 1);
        assert (port.writeback_failed && port.writeback_failed_line == B && !port.response)
        else begin
            $fatal(1, "Lost posted store did not report its line");
        end
        @(negedge clk);
        assert (!port.writeback_failed && !port.response)
        else begin
            $fatal(1, "Repeated posted store completion");
        end

        submit(IO + 6, 1, 1, 32'h1234, 0, 0, ACCESS_HALF);
        @(negedge clk);
        assert (bus.data_write && bus.data_mask == 8'hc0 && bus.data_write_data == 64'h1234_0000_0000_0000 &&
            bus.data_address == IO && peer.request == COHERENT_NONE)
        else begin
            $fatal(1, "Wrong device write lanes");
        end
        bus.data_wait = 0;
        bus.data_error = 1;
        @(negedge clk);
        bus.data_error = 0;
        bus.data_wait = 1;
        reply(1, 0, 1);
        if (memory_map_pkg::is_cacheable(A + `PRISM_RAM_BYTES)) begin
            port.valid = 1;
            port.write = 1;
            port.size = ACCESS_WORD;
            port.address = A + `PRISM_RAM_BYTES;
            @(posedge clk);
            assert (port.ready && port.hit && port.hit_fault && !bus.data_read && !bus.data_write)
            else begin
                $fatal(1, "Store beyond installed RAM did not fault at acceptance");
            end
            @(negedge clk);
            port.valid = 0;
        end
        submit(A, 0, 0, 0, 0);
        submit(B, 1, 0, 0, 0);

        if (WRITE_BUFFERS >= 2) begin
            join_install(1'b0, 1'b0, 1'b0);
            join_install(1'b1, 1'b0, 1'b0);
            join_install(1'b1, 1'b1, 1'b0);
            join_install(1'b0, 1'b0, 1'b1);
        end
        else begin
            reset_cache();
            submit(A, 0, 0, 0, 0);
            refill(A, 0);
            port.valid = 1;
            port.address = A + 4;
            port.id = 1;
            @(posedge clk);
            assert (!port.ready && port.response && port.response_id == 0)
            else begin
                $fatal(1, "Install with one write buffer: ready %b response %b", port.ready, port.response);
            end
            @(negedge clk);
            submit(A + 4, 1, 0, PATTERN + 32'd4, 1);
        end

        reset_cache();
        if (NUM_SETS >= 3) begin
            submit(A, 0, 1, PATTERN, 0);
            refill(A, 1);
            reply(0, 0, 0, 1);
            pair(A, 0, B, 1'b1, PATTERN);
            refill(B, 0);
            reply(0, PATTERN);
            pair(C, 1, A + 4, 1'b0, PATTERN + 32'd4);
            refill(C, 0);
            reply(1, PATTERN);
            pair(D, 0, A + 5, 1'b0, 32'hfe, 1'b1);
            refill(D, 0);
            reply(0, PATTERN);
            submit(A + 4, 1, 0, 32'h7654_fe14, 1);
            submit(A, 0, 0, PATTERN, 1);
            submit(D + 4, 1, 0, PATTERN + 32'd4, 1);
        end
        else begin
            $display("SKIP nonblocking_cache_tb pair: needs three sets, has %0d", NUM_SETS);
        end
        if (DWAYS == 2 && WRITE_BUFFERS == 2 && 4 * NUM_SETS * DLINE_BYTES <= `PRISM_RAM_BYTES) begin
            last_buffer(1'b1);
            last_buffer(1'b0);
        end
        else begin
            $display("SKIP nonblocking_cache_tb write buffers: needs two ways, two write buffers and four tags per set");
        end

        reset_cache();
        if (DWAYS == 2 && 3 * NUM_SETS * DLINE_BYTES <= `PRISM_RAM_BYTES) begin
            for (int tag = 0; tag < 2; tag++) begin
                submit(A + tag * NUM_SETS * DLINE_BYTES, 0, 0, 0, 0);
                refill(A + tag * NUM_SETS * DLINE_BYTES, 0);
                reply(0, PATTERN);
            end
            notices = 0;
            writes = 0;
            watching = 1;
            submit(A + 2 * NUM_SETS * DLINE_BYTES, 0, 0, 0, 0);
            refill(A + 2 * NUM_SETS * DLINE_BYTES, 0);
            reply(0, PATTERN);
            repeat (4) begin
                @(negedge clk);
            end
            watching = 0;
            assert (notices == 1 && writes == 0 && !dut.victims[0].valid)
            else begin
                $fatal(1, "Clean eviction: %0d notices, %0d write beats, buffer 0 valid %b", notices, writes,
                    dut.victims[0].valid);
            end
        end
        else begin
            $display("SKIP nonblocking_cache_tb notice: needs two ways and three tags per set");
        end

        reset_cache();
        if (POLICY == cache_replacement_pkg::LRU && DWAYS == 2 && 3 * NUM_SETS * DLINE_BYTES <= `PRISM_RAM_BYTES) begin
            word_t low;
            word_t high;
            for (int tag = 0; tag < 2; tag++) begin
                submit(A + tag * NUM_SETS * DLINE_BYTES, 0, 0, 0, 0);
                refill(A + tag * NUM_SETS * DLINE_BYTES, 0);
                reply(0, PATTERN);
            end
            port.address = A;
            #1;
            low = dut.matched_way == 0 ? A : A + NUM_SETS * DLINE_BYTES;
            high = low == A ? A + NUM_SETS * DLINE_BYTES : A;
            port.valid = 1;
            port.id = 0;
            port.write = 0;
            port.size = ACCESS_WORD;
            port.address = high;
            port.behind = 1;
            port.behind_address = low;
            port.behind_write = 0;
            port.behind_size = ACCESS_WORD;
            @(posedge clk);
            assert (port.ready && port.hit && !port.behind_queued && !port.behind_hit)
            else begin
                $fatal(1, "Hit pair: hit %b queued %b behind hit %b", port.hit, port.behind_queued, port.behind_hit);
            end
            @(negedge clk);
            port.address = low;
            port.behind = 0;
            @(posedge clk);
            assert (port.ready && port.hit)
            else begin
                $fatal(1, "Hit pair: the access behind the port did not hit next");
            end
            @(negedge clk);
            port.valid = 0;
            submit(A + 2 * NUM_SETS * DLINE_BYTES, 0, 0, 0, 0);
            refill(A + 2 * NUM_SETS * DLINE_BYTES, 0);
            reply(0, PATTERN);
            submit(high, 0, 0, PATTERN, 1);
            submit(low, 0, 0, 0, 0);
            refill(low, 0);
            reply(0, PATTERN);
        end
        else begin
            $display("SKIP nonblocking_cache_tb hit pair order: needs LRU, two ways and three tags per set");
        end
        reset_cache();
        $display("PASS nonblocking_cache_tb");
        $finish;
    end

    initial begin
        #20000;
        $fatal(1, "Timeout state=%s address=%h", dut.state.name(), bus.data_address);
    end
endmodule
