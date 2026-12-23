`include "dcache_if.vh"
`include "nonblocking_data_if.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "memory_map_pkg.vh"
`include "dcache_uarch_pkg.vh"

// Adapt dcache_if to the two-slot cache on rising clk. A hart that raises
// defer_ready gets its misses back on completion and can use the port for the
// next access. For any other hart, ordinary RAM stores are posted and the
// remaining misses hold the port until they complete. Asynchronous low n_rst
// cancels both slots.
module nonblocking_data (
    input logic clk,
    input logic n_rst,
    dcache_if.cache data,
    cache_fabric_if.dcache cache_bus,
    coherent_bus_if.cache coherence
);
    nonblocking_data_if port();
    logic waiting; // the enabled access is in a slot
    logic accepted;
    logic defers; // it may leave the port
    logic finished; // its response arrives
    logic capture_miss;

    nonblocking_cache engine(clk, n_rst, port, cache_bus, coherence, capture_miss);

    assign defers = data.defer_ready && !data.lock;
    assign port.valid = !waiting && (data.read_enable || data.write_enable);
    assign port.id = defers && data.access_id;
    assign port.address = data.address;
    assign port.size = data.size;
    assign port.write = data.write_enable;
    assign port.write_data = data.write_data;
    assign port.posted = data.write_enable && !data.lock && !data.defer_ready &&
        memory_map_pkg::is_reservable(data.address);
    assign port.behind = data.next_enable && defers && memory_map_pkg::is_reservable(data.next_address);
    assign port.behind_write = data.next_write;
    assign port.behind_address = data.next_address;
    assign port.behind_size = data.next_size;
    assign port.behind_write_data = data.next_write_data;
    assign port.clean = data.clean;
    assign port.halt = data.halt;
    assign port.lock = data.lock;
    assign accepted = port.valid && port.ready;
    assign finished = waiting && port.response;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            waiting <= 1'b0;
        end
        else if (finished) begin
            waiting <= 1'b0;
        end
        else if (accepted && !port.posted && !port.hit && !defers) begin
            waiting <= 1'b1;
        end
    end

    assign data.hit = (accepted && (port.posted || (port.hit && !port.hit_fault))) ||
        (finished && !port.response_fault);
    assign data.access_fault = (port.hit && port.hit_fault) || (finished && port.response_fault);
    assign data.read_data = waiting ? port.response_data : port.hit_data;
    assign data.deferred = accepted && defers && !port.hit;
    assign data.next_hit = port.behind_hit;
    assign data.next_deferred = port.behind_queued;
    assign data.next_read_data = port.behind_data;
    assign data.completion = port.response && !waiting;
    assign data.completion_id = port.response_id;
    assign data.completion_fault = port.response_fault;
    assign data.completion_data = port.response_data;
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
