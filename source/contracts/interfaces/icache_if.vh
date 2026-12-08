`ifndef ICACHE_IF_VH
`define ICACHE_IF_VH
`include "riscv_pkg.vh"

// The hart drives read_enable, word-aligned address and invalidate; the cache
// drives hit, read_data, access_fault and invalidate_done in their common clk
// domain. An enabled lookup completes at a rising edge with hit (usable data)
// or access_fault (failed fetch); retain the lookup until consumed or redirected.
// A redirect may change address during a refill: the saved bus beat completes
// first. read_data is the unqualified bank output even on misses/disabled reads;
// prediction may inspect it, but instruction consumption requires hit.
// A failed line remains faulted until reset, invalidation or an enabled
// lookup of another line. Disabling reads hides but preserves that fault.
// Hold invalidate until invalidate_done, then release before another request.
// Invalidation suppresses lookups, completes any outstanding fabric beat and
// clears all valid/fault state before acknowledging. Active-low asynchronous n_rst clears
// that state and any refill request. Miss/invalidate progress needs the fabric
// to complete the outstanding beat; one refill is outstanding at a time.
interface icache_if;
    import riscv_pkg::*;
    logic read_enable;
    logic hit;
    logic invalidate;
    logic invalidate_done;
    logic access_fault; // Failed enabled lookup; read_data is unusable.
    word_t address;
    word_t read_data;
    modport hart(output read_enable, address, invalidate, input hit, read_data, access_fault, invalidate_done);
    modport cache(input read_enable, address, invalidate, output hit, read_data, access_fault, invalidate_done);
endinterface
`endif
