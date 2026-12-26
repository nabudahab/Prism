// uncached_data with DIRECT = 1, under the terms that dcache_if.vh gives the direct
// connection. Drives every byte, halfword and word position of a beat
// as a load and as a store, with the payload in the byte lanes of its word. Checks the
// beat address, mask and lanes, that a request passes through unchanged and unanswered
// while the fabric waits, that completion takes the edge with wait low, that an error
// faults the access instead, and that clean and halt are acknowledged at once.
// Run: make sim source/caches/uncached/component.toml BENCH=uncached_data_tb

    logic direct_read = 1'b0;
    logic direct_write = 1'b0;
    bit direct_done = 1'b0;
    dcache_if direct_data();
    cache_fabric_if direct_bus();
    coherent_bus_if direct_coherent();
    assign direct_coherent.shared = 1'b0;
    assign direct_coherent.upgrade_wait = 1'b0;
    assign direct_coherent.lock_wait = 1'b0;
    assign direct_coherent.snoop_command = coherence_pkg::SNOOP_INVALIDATE;
    assign direct_coherent.snoop_address = 32'h1234;
    uncached_data #(.DIRECT(1'b1)) direct_dut(clk, n_rst, direct_data, direct_bus, direct_coherent);
    assign direct_data.read_enable = direct_read;
    assign direct_data.write_enable = direct_write;

    initial begin : direct_stimulus
        direct_data.probe_accept = 1'b0;
        direct_data.lock = 1'b0;
        direct_data.clean = 1'b0;
        direct_data.halt = 1'b0;
        direct_data.address = '0;
        direct_data.size = ACCESS_WORD;
        direct_data.write_data = 32'h44332211;
        direct_bus.data_read_data = 64'h88776655_ddccbbaa;
        direct_bus.data_wait = 1'b0;
        direct_bus.data_error = 1'b0;
        wait (n_rst);
        tick();
        for (int bytes = 1; bytes <= 4; bytes *= 2) begin
            for (int offset = 0; offset < 8; offset += bytes) begin
                for (int store = 0; store < 2; store++) begin
                    logic [7:0] lanes;
                    lanes = 8'((1 << bytes) - 1) << offset;
                    direct_data.address = 32'h80000130 + offset;
                    direct_data.size = bytes == 1 ? ACCESS_BYTE : bytes == 2 ? ACCESS_HALF : ACCESS_WORD;
                    direct_read = store == 0;
                    direct_write = store == 1;
                    direct_bus.data_wait = 1'b1;
                    direct_bus.data_error = 1'b1;
                    for (int edges = 0; edges < 4; edges++) begin
                        if (edges >= 2) begin
                            direct_bus.data_wait = 1'b0;
                            direct_bus.data_error = edges == 3;
                        end
                        #1;
                        check(direct_bus.data_read == direct_read && direct_bus.data_write == direct_write &&
                            direct_bus.data_address == 32'h80000130 && direct_bus.data_mask == lanes &&
                            direct_bus.data_write_data == 64'h44332211_44332211, "direct request");
                        check(direct_data.hit == (edges == 2) && direct_data.access_fault == (edges == 3),
                            "direct completion");
                        check(direct_data.read_data == (offset < 4 ? 32'hddccbbaa : 32'h88776655), "direct load lanes");
                        tick();
                    end
                end
            end
        end
        direct_read = 1'b0;
        direct_write = 1'b0;
        direct_bus.data_wait = 1'b1;
        #1;
        check(!direct_bus.data_read && !direct_bus.data_write && !direct_data.hit && !direct_data.access_fault &&
            !direct_data.clean_done && !direct_data.flushed, "idle direct channel");
        direct_data.clean = 1'b1;
        #1;
        check(direct_data.clean_done && !direct_data.flushed, "direct clean");
        direct_data.clean = 1'b0;
        direct_data.halt = 1'b1;
        #1;
        check(direct_data.flushed && !direct_data.clean_done, "direct halt");
        check(direct_coherent.request == coherence_pkg::COHERENT_NONE && !direct_coherent.lock &&
            direct_coherent.snoop_response == coherence_pkg::SNOOP_MISS && !direct_data.snooped &&
            !direct_data.writeback_failed, "direct coherence sideband");
        direct_done = 1'b1;
    end
