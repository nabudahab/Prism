`ifndef ICACHE_IF_VH
`define ICACHE_IF_VH
`include "riscv_pkg.vh"
`include "memory_bus_pkg.vh"

// The hart drives read_enable, word-aligned address and invalidate; the cache
// drives hit, read_data, read_beat, access_fault and invalidate_done in their
// common clk domain. An enabled lookup of the current address completes at a
// rising edge with hit (usable data) or access_fault (failed fetch). Hold the
// lookup until consumed or redirected. With both responses low, the lookup waits.
// A redirect may change address during a refill. The outstanding request
// drains, but its result can complete only a lookup matching the supplied
// data or failed line, never an unrelated redirected lookup.
// On hit, read_beat[31:0] holds the word at address & ~7 and read_beat[63:32]
// holds the word at (address & ~7) + 4. read_data is the half selected by
// address[2]. Both data outputs are unspecified without hit.
// A failed line remains faulted until reset, invalidation or an enabled
// lookup of another line. Disabling reads hides but preserves that fault.
// Hold invalidate through a rising edge with invalidate_done high, then
// hold invalidate low through a rising edge before another invalidation.
// Invalidation suppresses lookups, completes any outstanding fabric beat and
// clears all valid/fault state before acknowledging. Active-low asynchronous
// n_rst clears that state and any refill request. Miss/invalidate progress
// needs the fabric to complete the outstanding beat; one refill is outstanding
// at a time.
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
    modport hart(output read_enable, address, invalidate, input hit, read_data, read_beat, access_fault,
        invalidate_done);
    modport cache(input read_enable, address, invalidate, output hit, read_data, read_beat, access_fault,
        invalidate_done);
endinterface
`endif
