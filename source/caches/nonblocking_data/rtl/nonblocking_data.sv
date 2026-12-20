`include "dcache_if.vh"
`include "nonblocking_data_if.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "memory_map_pkg.vh"
`include "dcache_uarch_pkg.vh"

// Adapt dcache_if to the two-slot cache on rising clk. Post ordinary RAM
// stores so the hart can use the other slot. Reads, locked writes and MMIO
// retain the hart request through its response. Asynchronous low n_rst cancels both.
module nonblocking_data (
    input logic clk,
    input logic n_rst,
    dcache_if.cache data,
    cache_fabric_if.dcache cache_bus,
    coherent_bus_if.cache coherence
);
    nonblocking_data_if port();
    logic waiting;
    logic accepted;
    logic capture_miss;

    nonblocking_cache engine(clk, n_rst, port, cache_bus, coherence, capture_miss);

    assign port.valid = !waiting && (data.read_enable || data.write_enable);
    assign port.id = 1'b0;
    assign port.address = data.address;
    assign port.size = data.size;
    assign port.write = data.write_enable;
    assign port.write_data = data.write_data;
    assign port.posted = data.write_enable && !data.lock && memory_map_pkg::is_reservable(data.address);
    assign port.clean = data.clean;
    assign port.halt = data.halt;
    assign port.lock = data.lock;
    assign accepted = port.valid && port.ready;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            waiting <= 1'b0;
        end
        else if (port.response) begin
            waiting <= 1'b0;
        end
        else if (accepted && !port.posted) begin
            waiting <= 1'b1;
        end
    end

    assign data.hit = (accepted && port.posted) || (port.response && !port.fault);
    assign data.access_fault = port.response && port.fault;
    assign data.read_data = port.read_data;
    assign data.lock_wait = port.lock_wait;
    assign data.clean_done = port.clean_done;
    assign data.flushed = port.flushed;
    assign data.snooped = port.snooped;
    assign data.snooped_address = port.snooped_address;
    assign data.writeback_failed = port.writeback_failed;
    assign data.writeback_failed_line = port.writeback_failed_line;

`ifndef SYNTHESIS
    // The tile observers sample installed lines and the active fabric phase.
    wire dcache_uarch_pkg::dcache_set_t [dcache_uarch_pkg::NUM_SETS-1:0] cache = engine.cache;
    wire dcache_uarch_pkg::dcache_state_t state = engine.state;
    wire hit = data.hit;
`endif
endmodule
