`timescale 1ns/1ps
`include "riscv_pkg.vh"
`include "core_memory_pkg.vh"
`include "dcache_uarch_pkg.vh"
`include "memory_map_pkg.vh"
`include "memory_bus_pkg.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "dcache_if.vh"

// Blocking live-tag dcache with a delayed RAM/MMIO fabric model.
// Checks subword loads/stores, write-allocate, 2-way LRU dirty eviction,
// clean/halt maintenance, uncached MMIO framing, refill/writeback/MMIO faults,
// line-lock handshaking and snoop reporting across the configured DIDX_W.
// Run: make sim source/caches/live_data/component.toml BENCH=dcache_tb
module dcache_tb;
    import riscv_pkg::*;
    import core_memory_pkg::*;
    import dcache_uarch_pkg::*;
    import memory_bus_pkg::*;

    localparam word_t RAM_BASE = memory_map_pkg::RAM_BASE;
    localparam word_t DEVICE_ADDR = 32'h40010000; // Outside cacheable RAM.
    localparam int LINE_BYTES = 1 << (DBLK_W + DBYT_W);
    localparam longint CACHEABLE_BYTES = longint'(memory_map_pkg::RAM_LAST) - longint'(RAM_BASE) + 1;
    localparam longint SET_STRIDE_BYTES = longint'(NUM_SETS) * LINE_BYTES;
    localparam bit FITS = 4 * SET_STRIDE_BYTES <= CACHEABLE_BYTES;
    localparam int MODEL_WORDS = FITS ? int'(4 * SET_STRIDE_BYTES / 4) : 4;
    localparam int SCAN_EDGES = NUM_SETS;

    logic clk = 1'b0;
    logic n_rst = 1'b0;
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

    dcache DUT (
        .clk(clk),
        .n_rst(n_rst),
        .dcache(request),
        .cache_bus(bus),
        .coherence(coherent)
    );

    word_t memory[0:MODEL_WORDS-1];
    beat_t device_word = 64'hfedcba98_76543210;

    int delay_cycles = 2;
    int age = 0;
    logic pending = 1'b0;
    logic fail_read = 1'b0;
    logic fail_write = 1'b0;
    word_t fail_address = '0;
    logic fail_any = 1'b0;

    logic saved_read = 1'b0;
    logic saved_write = 1'b0;
    word_t saved_address = '0;
    beat_t saved_wdata = '0;
    byte_mask_t saved_mask = '0;

    int fabric_reads = 0;
    int fabric_writes = 0;
    int wb_errors = 0;
    word_t last_wb_error_line = '0;

    wire active = bus.data_read || bus.data_write;
    wire in_ram = memory_map_pkg::is_cacheable(bus.data_address) &&
        ((bus.data_address - RAM_BASE) < word_t'(MODEL_WORDS * 4));
    wire [31:0] word_index = (bus.data_address - RAM_BASE) >> 2;

    assign bus.data_wait = !pending || age < delay_cycles;
    assign bus.data_error = !bus.data_wait && active &&
        (fail_any || bus.data_address == fail_address) &&
        (bus.data_write ? fail_write : fail_read);
    assign bus.data_read_data = !active ? 64'hbad1_bad1_bad1_bad1 :
        in_ram ? {memory[word_index + 1], memory[word_index]} : device_word;

    always @(posedge clk) begin
        if (!n_rst) begin
            pending <= 1'b0;
            age <= 0;
        end
        else begin
            assert (coherent.request == coherence_pkg::COHERENT_NONE &&
                coherent.snoop_response == coherence_pkg::SNOOP_MISS)
            else begin
                $fatal(1, "live_data dcache drove unexpected coherence outputs");
            end

            if (request.writeback_failed) begin
                wb_errors <= wb_errors + 1;
                last_wb_error_line <= request.writeback_failed_line;
            end

            if (pending) begin
                assert (bus.data_read == saved_read && bus.data_write == saved_write &&
                    bus.data_address == saved_address && bus.data_write_data == saved_wdata &&
                    bus.data_mask == saved_mask)
                else begin
                    $fatal(1, "Fabric request changed while stalled");
                end

                if (!bus.data_wait) begin
                    if (bus.data_read) begin
                        fabric_reads <= fabric_reads + 1;
                    end
                    if (bus.data_write) begin
                        fabric_writes <= fabric_writes + 1;
                        if (!bus.data_error) begin
                            if (in_ram) begin
                                for (int lane = 0; lane < 4; lane++) begin
                                    if (bus.data_mask[lane]) begin
                                        memory[word_index][8 * lane +: 8] <= bus.data_write_data[8 * lane +: 8];
                                    end
                                    if (bus.data_mask[lane + 4]) begin
                                        memory[word_index + 1][8 * lane +: 8] <= bus.data_write_data[32 + 8 * lane +: 8];
                                    end
                                end
                            end
                            else begin
                                for (int lane = 0; lane < 8; lane++) begin
                                    if (bus.data_mask[lane]) begin
                                        device_word[8 * lane +: 8] <= bus.data_write_data[8 * lane +: 8];
                                    end
                                end
                            end
                        end
                    end
                    pending <= 1'b0;
                    age <= 0;
                end
                else begin
                    age <= age + 1;
                end
            end
            else if (active) begin
                pending <= 1'b1;
                age <= 0;
                saved_read <= bus.data_read;
                saved_write <= bus.data_write;
                saved_address <= bus.data_address;
                saved_wdata <= bus.data_write_data;
                saved_mask <= bus.data_mask;
            end
        end
    end

    task automatic idle_request;
        request.read_enable = 1'b0;
        request.write_enable = 1'b0;
        request.address = '0;
        request.write_data = '0;
        request.size = ACCESS_WORD;
        request.halt = 1'b0;
        request.clean = 1'b0;
        request.lock = 1'b0;
        request.probe_accept = 1'b0;
        request.probe_address = '0;
        request.probe_size = ACCESS_WORD;
    endtask

    task automatic reset_dut;
        idle_request();
        fail_read = 1'b0;
        fail_write = 1'b0;
        fail_any = 1'b0;
        fail_address = '0;
        lock_wait_drive = 1'b0;
        snoop_cmd_drive = coherence_pkg::SNOOP_NONE;
        snoop_addr_drive = '0;
        n_rst = 1'b0;
        repeat (3) begin
            @(negedge clk);
        end
        n_rst = 1'b1;
        @(negedge clk);
    endtask

    task automatic do_load(
        input word_t address,
        input access_size_t size,
        output word_t value,
        output bit faulted,
        output int cycles
    );
        int waited;
        waited = 0;
        faulted = 1'b0;
        @(negedge clk);
        request.read_enable = 1'b1;
        request.write_enable = 1'b0;
        request.address = address;
        request.size = size;
        #1;
        while (!request.hit && !request.access_fault) begin
            @(posedge clk);
            waited++;
            if (waited > 64) begin
                $fatal(1, "Timeout waiting for load at %08x", address);
            end
            #1;
        end
        faulted = request.access_fault;
        value = request.read_data;
        cycles = waited;
        @(posedge clk);
        @(negedge clk);
        request.read_enable = 1'b0;
    endtask

    task automatic do_store(
        input word_t address,
        input access_size_t size,
        input word_t value,
        output bit faulted,
        output int cycles
    );
        int waited;
        waited = 0;
        faulted = 1'b0;
        @(negedge clk);
        request.read_enable = 1'b0;
        request.write_enable = 1'b1;
        request.address = address;
        request.write_data = value;
        request.size = size;
        #1;
        while (!request.hit && !request.access_fault) begin
            @(posedge clk);
            waited++;
            if (waited > 64) begin
                $fatal(1, "Timeout waiting for store at %08x", address);
            end
            #1;
        end
        faulted = request.access_fault;
        cycles = waited;
        @(posedge clk);
        @(negedge clk);
        request.write_enable = 1'b0;
    endtask

    task automatic run_clean;
        int waited;
        waited = 0;
        @(negedge clk);
        request.clean = 1'b1;
        #1;
        while (!request.clean_done) begin
            assert (!request.flushed)
            else begin
                $fatal(1, "flushed asserted during clean");
            end
            @(posedge clk);
            waited++;
            if (waited > 128 + 2 * SCAN_EDGES) begin
                $fatal(1, "Timeout waiting for clean_done");
            end
            #1;
        end
        @(negedge clk);
        request.clean = 1'b0;
        @(posedge clk);
    endtask

    task automatic run_halt;
        int waited;
        waited = 0;
        @(negedge clk);
        request.halt = 1'b1;
        #1;
        while (!request.flushed) begin
            assert (!request.clean_done)
            else begin
                $fatal(1, "clean_done asserted during halt");
            end
            @(posedge clk);
            waited++;
            if (waited > 128 + 2 * SCAN_EDGES) begin
                $fatal(1, "Timeout waiting for flushed");
            end
            #1;
        end
        @(negedge clk);
        request.halt = 1'b0;
        @(posedge clk);
    endtask

    initial begin
        word_t rdata;
        bit faulted;
        int cycles;
        int reads_before;
        int writes_before;
        word_t set0_a;
        word_t set0_b;
        word_t set0_c;
        word_t last_set;

        if (!FITS) begin
            $display("SKIP dcache_tb: 4 set strides (%0d bytes) exceed cacheable RAM (%0d bytes)",
                4 * SET_STRIDE_BYTES, CACHEABLE_BYTES);
            $display("PASS: dcache_tb skipped (geometry exceeds RAM window)");
            $finish;
        end

        for (int i = 0; i < MODEL_WORDS; i++) begin
            memory[i] = 32'h1000_0000 + word_t'(i);
        end

        set0_a = RAM_BASE;
        set0_b = RAM_BASE + word_t'(SET_STRIDE_BYTES);
        set0_c = RAM_BASE + word_t'(2 * SET_STRIDE_BYTES);
        last_set = RAM_BASE + word_t'((NUM_SETS - 1) * LINE_BYTES);

        reset_dut();

        // 1. Cold load miss, warm hit, subword loads and stores.
        memory[0] = 32'haabb_ccdd;
        memory[1] = 32'h1122_3344;
        do_load(set0_a, ACCESS_WORD, rdata, faulted, cycles);
        assert (!faulted && rdata == 32'haabb_ccdd && cycles > 0)
        else begin
            $fatal(1, "Cold load mismatch: rdata=%08x fault=%b cycles=%0d", rdata, faulted, cycles);
        end

        // Warm hit on word, halfword and byte offsets completes with zero wait cycles.
        do_load(set0_a + 32'd4, ACCESS_WORD, rdata, faulted, cycles);
        assert (!faulted && rdata == 32'h1122_3344 && cycles == 0)
        else begin
            $fatal(1, "Warm word hit mismatch: rdata=%08x cycles=%0d", rdata, cycles);
        end

        do_load(set0_a + 32'd2, ACCESS_HALF, rdata, faulted, cycles);
        assert (!faulted && rdata == 32'h0000_aabb && cycles == 0)
        else begin
            $fatal(1, "Warm halfword hit mismatch: rdata=%08x cycles=%0d", rdata, cycles);
        end

        do_load(set0_a + 32'd1, ACCESS_BYTE, rdata, faulted, cycles);
        assert (!faulted && rdata == 32'h0000_00cc && cycles == 0)
        else begin
            $fatal(1, "Warm byte hit mismatch: rdata=%08x cycles=%0d", rdata, cycles);
        end

        // Subword store hits merge into resident line.
        do_store(set0_a + 32'd1, ACCESS_BYTE, 32'h0000_0055, faulted, cycles);
        assert (!faulted && cycles == 0)
        else begin
            $fatal(1, "Warm byte store failed");
        end
        do_store(set0_a + 32'd2, ACCESS_HALF, 32'h0000_7766, faulted, cycles);
        assert (!faulted && cycles == 0)
        else begin
            $fatal(1, "Warm halfword store failed");
        end
        do_load(set0_a, ACCESS_WORD, rdata, faulted, cycles);
        assert (!faulted && rdata == 32'h7766_55dd && cycles == 0)
        else begin
            $fatal(1, "Merged subword store mismatch: got %08x", rdata);
        end

        // 2. Write-allocate store miss into way 1, then LRU dirty eviction of way 1.
        memory[int'(SET_STRIDE_BYTES / 4)] = 32'hdead_beef;
        do_store(set0_b + 32'd1, ACCESS_BYTE, 32'h0000_0099, faulted, cycles);
        assert (!faulted && cycles > 0)
        else begin
            $fatal(1, "Write-allocate store miss failed");
        end
        do_load(set0_b, ACCESS_WORD, rdata, faulted, cycles);
        assert (!faulted && rdata == 32'hdead_99ef && cycles == 0)
        else begin
            $fatal(1, "Write-allocate readback mismatch: got %08x", rdata);
        end

        // Touch way 0 (set0_a) so way 1 (set0_b) becomes the LRU victim.
        do_load(set0_a, ACCESS_WORD, rdata, faulted, cycles);
        assert (!faulted && cycles == 0)
        else begin
            $fatal(1, "Touch set0_a failed");
        end

        writes_before = fabric_writes;
        do_load(set0_c, ACCESS_WORD, rdata, faulted, cycles);
        assert (!faulted && fabric_writes == writes_before + 2)
        else begin
            $fatal(1, "Dirty eviction did not write back 2 beats: delta=%0d", fabric_writes - writes_before);
        end
        assert (memory[int'(SET_STRIDE_BYTES / 4)] == 32'hdead_99ef)
        else begin
            $fatal(1, "Evicted line not written to memory: got %08x", memory[int'(SET_STRIDE_BYTES / 4)]);
        end

        // 3. Clean and halt maintenance write back dirty lines including the last set.
        do_store(last_set + 32'd12, ACCESS_WORD, 32'hcafe_babe, faulted, cycles);
        assert (!faulted)
        else begin
            $fatal(1, "Store to last set failed");
        end
        run_clean();
        assert (memory[0] == 32'h7766_55dd &&
            memory[int'((last_set - RAM_BASE) / 4) + 3] == 32'hcafe_babe)
        else begin
            $fatal(1, "Clean did not flush all dirty lines");
        end

        do_store(last_set, ACCESS_WORD, 32'h1357_9bdf, faulted, cycles);
        assert (!faulted)
        else begin
            $fatal(1, "Second store to last set failed");
        end
        run_halt();
        assert (memory[int'((last_set - RAM_BASE) / 4)] == 32'h1357_9bdf)
        else begin
            $fatal(1, "Halt did not flush dirty line");
        end

        // 4. Uncached MMIO reads and writes bypass the cache and preserve byte lanes.
        reads_before = fabric_reads;
        writes_before = fabric_writes;
        do_load(DEVICE_ADDR + 32'd4, ACCESS_WORD, rdata, faulted, cycles);
        assert (!faulted && rdata == 32'hfedc_ba98 && fabric_reads == reads_before + 1)
        else begin
            $fatal(1, "Uncached word read mismatch: rdata=%08x fault=%b", rdata, faulted);
        end
        do_store(DEVICE_ADDR + 32'd1, ACCESS_BYTE, 32'h0000_00ab, faulted, cycles);
        assert (!faulted && fabric_writes == writes_before + 1 && device_word == 64'hfedcba98_7654ab10)
        else begin
            $fatal(1, "Uncached byte write mismatch: device=%016x", device_word);
        end
        do_load(DEVICE_ADDR + 32'd0, ACCESS_HALF, rdata, faulted, cycles);
        assert (!faulted && rdata == 32'h0000_ab10)
        else begin
            $fatal(1, "Uncached halfword read mismatch: rdata=%08x", rdata);
        end

        // 5. Refill, MMIO and write-back error reporting.
        reset_dut();
        fail_read = 1'b1;
        fail_address = set0_a;
        do_load(set0_a, ACCESS_WORD, rdata, faulted, cycles);
        assert (faulted)
        else begin
            $fatal(1, "Refill low-beat error did not raise access_fault");
        end
        fail_read = 1'b0;
        // Failed refill must not install a valid line, so the retry must miss.
        do_load(set0_a, ACCESS_WORD, rdata, faulted, cycles);
        assert (!faulted && cycles > 0)
        else begin
            $fatal(1, "Failed refill installed a valid line");
        end

        fail_read = 1'b1;
        fail_address = set0_b + 32'd8;
        do_load(set0_b, ACCESS_WORD, rdata, faulted, cycles);
        assert (faulted)
        else begin
            $fatal(1, "Refill high-beat error did not raise access_fault");
        end
        fail_read = 1'b0;

        fail_read = 1'b1;
        fail_address = DEVICE_ADDR;
        do_load(DEVICE_ADDR, ACCESS_WORD, rdata, faulted, cycles);
        assert (faulted)
        else begin
            $fatal(1, "Uncached read error did not raise access_fault");
        end
        fail_read = 1'b0;

        // Dirty a line and fail its write-back during clean.
        do_store(set0_a, ACCESS_WORD, 32'h55aa_55aa, faulted, cycles);
        assert (!faulted)
        else begin
            $fatal(1, "Store before writeback error failed");
        end
        fail_write = 1'b1;
        fail_any = 1'b1;
        wb_errors = 0;
        run_clean();
        fail_write = 1'b0;
        fail_any = 1'b0;
        assert (wb_errors == 1 && last_wb_error_line == set0_a)
        else begin
            $fatal(1, "Writeback error report mismatch: count=%0d line=%08x", wb_errors, last_wb_error_line);
        end

        // 6. Line lock handshake and snoop reporting.
        reset_dut();
        do_load(set0_a, ACCESS_WORD, rdata, faulted, cycles);
        assert (!faulted)
        else begin
            $fatal(1, "Warmup load before lock test failed");
        end
        @(negedge clk);
        lock_wait_drive = 1'b1;
        request.lock = 1'b1;
        request.address = set0_a;
        @(posedge clk);
        #1;
        assert (coherent.lock && coherent.lock_address == set0_a && request.lock_wait)
        else begin
            $fatal(1, "Lock request not forwarded while waiting");
        end
        @(negedge clk);
        lock_wait_drive = 1'b0;
        @(posedge clk);
        #1;
        assert (coherent.lock && !request.lock_wait)
        else begin
            $fatal(1, "Lock grant did not clear lock_wait");
        end
        @(negedge clk);
        request.write_enable = 1'b1;
        request.write_data = 32'h0bad_c0de;
        @(posedge clk);
        #1;
        assert (request.hit)
        else begin
            $fatal(1, "Locked warm store did not hit");
        end
        @(posedge clk);
        #1;
        assert (!coherent.lock && request.lock_wait)
        else begin
            $fatal(1, "Lock did not end after locked write");
        end
        @(negedge clk);
        request.lock = 1'b0;
        request.write_enable = 1'b0;

        snoop_cmd_drive = coherence_pkg::SNOOP_INVALIDATE;
        snoop_addr_drive = set0_b;
        @(posedge clk);
        #1;
        assert (request.snooped && request.snooped_address == set0_b)
        else begin
            $fatal(1, "Snoop report mismatch: snooped=%b addr=%08x", request.snooped, request.snooped_address);
        end
        @(negedge clk);
        snoop_cmd_drive = coherence_pkg::SNOOP_NONE;
        @(posedge clk);
        #1;
        assert (!request.snooped)
        else begin
            $fatal(1, "Snoop report did not clear");
        end

        $display("PASS: live_data dcache_tb (DIDX_W=%0d)", DIDX_W);
        $finish;
    end
endmodule
