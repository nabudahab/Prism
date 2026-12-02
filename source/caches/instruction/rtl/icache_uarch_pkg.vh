`ifndef ICACHE_UARCH_PKG_VH
`define ICACHE_UARCH_PKG_VH
`include "riscv_pkg.vh"
`include "icache_config.vh"
package icache_uarch_pkg;
    import riscv_pkg::*;
    parameter int IIDX_W = `PRISM_ICACHE_IIDX_W; // Manifest: log2 of the number of direct-mapped lines.
    localparam int IBYT_W = 3; // The RTL fixes one 64-bit fabric beat per line.
    localparam int ITAG_W = 32 - IIDX_W - IBYT_W;
    typedef struct packed {
        logic valid;
        logic [ITAG_W-1:0] tag;
        word_t [1:0] data;
    } iline_t;
    // The registered fabric request bit doubles as the controller state.
    typedef enum logic {ICACHE_READY = 1'b0, ICACHE_FILL = 1'b1} icache_state_t;
endpackage
`endif
