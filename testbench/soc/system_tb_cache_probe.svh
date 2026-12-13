// One instance per allocating cache. CACHE_CHANNEL is 0 for instruction
// and 1 for data. PRISM_CACHE_TILE names this hart's tile in the SoC bench.
initial begin
    prism_cache_start(CACHE_HART, CACHE_CHANNEL, CACHE_SETS, CACHE_WAYS, CACHE_LINE_BYTES);
end

// TODO: Call prism_cache_event(CACHE_HART, CACHE_CHANNEL, cycle, kind,
// address, miss, evicted, victim_address) once per logical reference.
// Event kinds match EventKind in verification/cache/cache_trace.hpp.
// For Base and Singlecycle, start at `PRISM_CACHE_TILE.instruction_cache
// and `PRISM_CACHE_TILE.data_cache. Hazard3 places both under .caches.
// In icache, ICACHE_READY captures a miss before fill_way loads. In dcache,
// capture_miss marks a demand miss. The coherent cache also exposes
// capture_drain, snoop_drop and separate demand and drain victims.
always @(posedge `PRISM_CACHE_TILE.clk) begin
    if (`PRISM_CACHE_TILE.n_rst) begin
        // TODO: Separate miss capture from retries and refill beats. Skip
        // MMIO, distinguish queue drains and preserve invalidation order.
    end
end
