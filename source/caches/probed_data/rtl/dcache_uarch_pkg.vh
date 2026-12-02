`ifndef DCACHE_UARCH_PKG_VH
`define DCACHE_UARCH_PKG_VH
`include "riscv_pkg.vh"
`include "coherence_pkg.vh"
`include "dcache_config.vh"
package dcache_uarch_pkg;
    parameter int DIDX_W = `PRISM_DCACHE_DIDX_W; // Manifest: log2 of the number of sets.
    // The RTL fixes line size, CPU word size and two-way replacement.
    localparam int DBLK_W = 2; // Four 32-bit words per line.
    localparam int DBYT_W = 2; // Four bytes per CPU word.
    localparam int DWAYS = 2; // The replacement controller implements two ways.
    localparam int DTAG_W = 32 - DIDX_W - DBLK_W - DBYT_W;
    localparam int NUM_SETS = 1 << DIDX_W;
    parameter int STORE_QUEUE_SIZE = `PRISM_DCACHE_STORE_QUEUE_SIZE; // Manifest: completed stores held ahead of the cache; 0 removes the queue.
    // The manifest chooses the coherence protocol implemented by this cache.
    parameter coherence_pkg::coherence_protocol_t COHERENCE_PROTOCOL = coherence_pkg::`PRISM_DCACHE_COHERENCE_PROTOCOL;
`include "dcache_types.vh"
    typedef struct packed {
        coherence_pkg::cache_state_t state;
        logic [DTAG_W-1:0] tag;
        riscv_pkg::word_t [(1 << DBLK_W)-1:0] data;
    } dline_t;
    typedef struct packed {
        dline_t [DWAYS-1:0] frames;
        logic lru; // Way opposite the most recent access; a demand refill's held hit updates it.
    } dcache_set_t;
    // Frame queries let tile observers inspect either metadata representation.
    function automatic logic frame_valid(input dline_t frame);
        return frame.state != coherence_pkg::INVALID;
    endfunction

    function automatic logic frame_modified(input dline_t frame);
        return frame.state == coherence_pkg::MODIFIED;
    endfunction
endpackage
`endif
