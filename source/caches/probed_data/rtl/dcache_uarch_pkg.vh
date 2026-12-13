`ifndef DCACHE_UARCH_PKG_VH
`define DCACHE_UARCH_PKG_VH
`include "riscv_pkg.vh"
`include "cache_replacement_pkg.vh"
`include "coherence_pkg.vh"
`include "dcache_config.vh"
package dcache_uarch_pkg;
    localparam cache_replacement_pkg::policy_t POLICY = cache_replacement_pkg::`PRISM_DCACHE_REPLACEMENT_POLICY;
    localparam int RANDOM_SEED = `PRISM_DCACHE_RANDOM_SEED;
`ifdef PRISM_DCACHE_PLRU_LEVELS
    localparam int PLRU_LEVELS = `PRISM_DCACHE_PLRU_LEVELS;
`else
    localparam int PLRU_LEVELS = 0; // Binary tree for the elaborated way count.
`endif
    parameter int DIDX_W = `PRISM_DCACHE_DIDX_W; // Manifest: log2 of the number of sets.
    parameter int DWAYS = `PRISM_DCACHE_DWAYS; // Lines per set.
    parameter int DLINE_BYTES = `PRISM_DCACHE_DLINE_BYTES; // Bytes per coherent line.
    localparam int WAY_W = DWAYS > 1 ? $clog2(DWAYS) : 1;
    typedef logic [WAY_W-1:0] way_t;
    localparam int DBYT_W = 2; // Four bytes per CPU word.
    localparam int DBLK_W = $clog2(DLINE_BYTES) - DBYT_W; // Word offset within a line.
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
