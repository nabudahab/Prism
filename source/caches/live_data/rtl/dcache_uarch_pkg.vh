`ifndef DCACHE_UARCH_PKG_VH
`define DCACHE_UARCH_PKG_VH
`include "riscv_pkg.vh"
`include "dcache_config.vh"
package dcache_uarch_pkg;
    parameter int DIDX_W = `PRISM_DCACHE_DIDX_W; // Manifest: log2 of the number of sets.
    // The RTL fixes line size, CPU word size and two-way replacement.
    localparam int DBLK_W = 2; // Four 32-bit words per line.
    localparam int DBYT_W = 2; // Four bytes per CPU word.
    localparam int DWAYS = 2; // The replacement controller implements two ways.
    localparam int DTAG_W = 32 - DIDX_W - DBLK_W - DBYT_W;
    localparam int NUM_SETS = 1 << DIDX_W;
`include "dcache_types.vh"
    typedef struct packed {
        logic valid;
        logic dirty;
        logic [DTAG_W-1:0] tag;
        riscv_pkg::word_t [(1 << DBLK_W)-1:0] data;
    } dline_t;
    typedef struct packed {
        dline_t [DWAYS-1:0] frames;
        logic lru; // way chosen for the next replacement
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
