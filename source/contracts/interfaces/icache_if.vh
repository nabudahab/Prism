`ifndef ICACHE_IF_VH
`define ICACHE_IF_VH
`include "riscv_pkg.vh"
`include "memory_bus_pkg.vh"

// The hart drives read_enable, word-aligned address, defer_ready and invalidate;
// the cache drives the rest in their common clk domain. An enabled lookup of the
// current address completes at a rising edge with hit (usable data) or
// access_fault (failed fetch). Hold the lookup until consumed or redirected.
// With both responses low, the lookup waits.
// A redirect may change address during a refill. The outstanding request
// drains, but its result can complete only a lookup matching the supplied
// data or failed line, never an unrelated redirected lookup.
// On hit, read_beat[31:0] holds the word at address & ~7 and read_beat[63:32]
// holds the word at (address & ~7) + 4. read_data is the half selected by
// address[2]. Both data outputs are unspecified without hit.
// A hart that can take a miss later holds defer_ready high. A cache may then
// answer a lookup with deferred: it leaves the port, and the hart may enable
// another lookup on the next cycle. The deferred one finishes in a later cycle
// with completion and completion_beat, or with completion_fault in place of the
// beat, and is consumed on that edge. Up to two are deferred, and they complete
// in the order they left the port. Every deferred lookup completes, also after a
// redirect. Enable invalidation only with none deferred. A cache that never
// defers ties deferred and completion low.
// A failed line remains faulted until reset, invalidation or an enabled
// lookup of another line. Disabling reads hides but preserves that fault. A
// fault that a deferred lookup receives is not retained.
// Hold invalidate through a rising edge with invalidate_done high, then
// hold invalidate low through a rising edge before another invalidation.
// Invalidation suppresses lookups, completes any outstanding fabric beat and
// clears all valid/fault state before acknowledging. Active-low asynchronous
// n_rst clears that state and any refill request. Miss/invalidate progress
// needs the fabric to complete the outstanding beat; one refill is outstanding
// on the fabric at a time.
// Direct connection: a transport whose entry point defines PRISM_ICACHE_DIRECT has a
// parameter DIRECT. DIRECT = 1 joins the hart to the fabric without storage, for a hart
// that holds each lookup and its address until it completes, enables none in reset or
// before the first rising clk after it, and raises invalidate only with no lookup
// enabled. The transport then keeps no fault: access_fault completes one lookup, and
// the next one reads the fabric again, also in the same line. invalidate_done follows
// invalidate in the same cycle, because there is nothing to clear.
interface icache_if;
    import riscv_pkg::*;
    logic read_enable;
    logic hit;
    logic invalidate;
    logic invalidate_done;
    logic access_fault; // Failed enabled lookup; read_data and read_beat are unusable.
    word_t address;
    word_t read_data;
    memory_bus_pkg::beat_t read_beat;
    logic defer_ready; // Hart to cache: this lookup may leave the port unfinished.
    logic deferred; // Cache to hart: the lookup leaves the port and completes later.
    logic completion; // Cache to hart: the oldest deferred lookup finishes.
    logic completion_fault; // It failed; completion_beat is meaningless.
    memory_bus_pkg::beat_t completion_beat; // Laid out like read_beat.
    modport hart(output read_enable, address, invalidate, defer_ready, input hit, read_data, read_beat, access_fault,
        deferred, completion, completion_fault, completion_beat, invalidate_done);
    modport cache(input read_enable, address, invalidate, defer_ready, output hit, read_data, read_beat,
        access_fault, deferred, completion, completion_fault, completion_beat, invalidate_done);
endinterface
`endif
