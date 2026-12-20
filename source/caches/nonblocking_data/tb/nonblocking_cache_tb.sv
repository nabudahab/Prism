`timescale 1ns/1ps
`include "nonblocking_data_if.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "memory_map_pkg.vh"
`include "dcache_uarch_pkg.vh"

// A two-ID requester drives the cache against a paused fabric. The bench
// controls every response beat and checks bypass, coalescing, full slots,
// subword stores, fault fanout, posted losses, uncached IO and reset.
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
        assert (port.response == immediate && !port.fault &&
            (!immediate || (port.response_id == id && (write || port.read_data == data))))
        else begin
            $fatal(1, "Address %h expected immediate=%b id=%b data=%h, got %b %b %h",
                address, immediate, id, data, port.response, port.response_id, port.read_data);
        end
        @(negedge clk);
        port.valid = 0;
        port.posted = 0;
    endtask

    task automatic reply(input bit id, input word_t data, input bit fault = 0, input bit write = 0);
        @(posedge clk);
        assert (port.response && port.response_id == id && port.fault == fault &&
            (fault || write || port.read_data == data))
        else begin
            $fatal(1, "Expected id=%b data=%h fault=%b, got valid=%b id=%b data=%h fault=%b",
                id, data, fault, port.response, port.response_id, port.read_data, port.fault);
        end
        @(negedge clk);
    endtask

    task automatic refill(input word_t address, input bit exclusive, input bit fail = 0);
        while (!bus.data_read) begin
            @(negedge clk);
        end
        for (int beat = 0; beat < LINE_BEATS; beat++) begin
            bus.data_wait = 0;
            bus.data_read_data = {PATTERN + 32'd4, PATTERN};
            bus.data_error = fail && beat == LINE_BEATS - 1;
            @(posedge clk);
            assert (bus.data_read && !bus.data_write && bus.data_address == address + 8 * beat &&
                peer.request == (exclusive ? COHERENT_READ_EXCLUSIVE : COHERENT_READ) && !port.response)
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
            assert (port.ready && port.response && port.fault && !bus.data_read && !bus.data_write)
            else begin
                $fatal(1, "Store beyond installed RAM did not fault at acceptance");
            end
            @(negedge clk);
            port.valid = 0;
        end
        submit(A, 0, 0, 0, 0);
        submit(B, 1, 0, 0, 0);
        reset_cache();
        $display("PASS nonblocking_cache_tb");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "Timeout state=%s address=%h", dut.state.name(), bus.data_address);
    end
endmodule
