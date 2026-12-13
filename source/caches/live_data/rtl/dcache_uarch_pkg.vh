`ifndef DCACHE_UARCH_PKG_VH
`define DCACHE_UARCH_PKG_VH
`include "riscv_pkg.vh"
`include "cache_replacement_pkg.vh"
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
    parameter int DWAYS = `PRISM_DCACHE_DWAYS; // Manifest: lines per set.
    parameter int DLINE_BYTES = `PRISM_DCACHE_DLINE_BYTES; // Manifest: bytes per line, whole 64-bit beats.
    localparam int DBYT_W = 2; // Four bytes per CPU word.
    localparam int DBLK_W = $clog2(DLINE_BYTES) - DBYT_W; // Word offset within a line.
    localparam int DTAG_W = 32 - DIDX_W - DBLK_W - DBYT_W;
    localparam int NUM_SETS = 1 << DIDX_W;
`include "dcache_types.vh"
    // The cache module derives its own frame types from its parameters; with
    // the default parameters they match these, which tile observers use.
    typedef struct packed {
        logic valid;
        logic dirty;
        logic [DTAG_W-1:0] tag;
        riscv_pkg::word_t [(1 << DBLK_W)-1:0] data;
    } dline_t;
    typedef struct packed {
        dline_t [DWAYS-1:0] frames;
    } dcache_set_t;

    // Frame queries let tile observers inspect either metadata representation.
    function automatic logic frame_valid(input dline_t frame);
        return frame.valid;
    endfunction

    function automatic logic frame_modified(input dline_t frame);
        return frame.valid && frame.dirty;
    endfunction
endpackage
`endif
