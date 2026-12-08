`ifndef ICACHE_UARCH_PKG_VH
`define ICACHE_UARCH_PKG_VH
`include "riscv_pkg.vh"
`include "icache_config.vh"
package icache_uarch_pkg;
    import riscv_pkg::*;
    parameter int IIDX_W = `PRISM_ICACHE_IIDX_W; // Manifest: log2 of the number of sets.
    parameter int IWAYS = `PRISM_ICACHE_IWAYS; // Manifest: lines per set.
    parameter int ILINE_BYTES = `PRISM_ICACHE_ILINE_BYTES; // Manifest: bytes per line, whole 64-bit beats.
    localparam int IBYT_W = $clog2(ILINE_BYTES); // Address bits below the set index.
    localparam int ITAG_W = 32 - IIDX_W - IBYT_W;
    // The registered fabric request bit doubles as the controller state.
    typedef enum logic {ICACHE_READY = 1'b0, ICACHE_FILL = 1'b1} icache_state_t;
endpackage
`endif
