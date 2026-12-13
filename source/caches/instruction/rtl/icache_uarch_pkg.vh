`ifndef ICACHE_UARCH_PKG_VH
`define ICACHE_UARCH_PKG_VH
`include "riscv_pkg.vh"
`include "cache_replacement_pkg.vh"
`include "icache_config.vh"
package icache_uarch_pkg;
    import riscv_pkg::*;
    localparam cache_replacement_pkg::policy_t POLICY = cache_replacement_pkg::`PRISM_ICACHE_REPLACEMENT_POLICY;
    localparam int RANDOM_SEED = `PRISM_ICACHE_RANDOM_SEED;
`ifdef PRISM_ICACHE_PLRU_LEVELS
    localparam int PLRU_LEVELS = `PRISM_ICACHE_PLRU_LEVELS;
`else
    localparam int PLRU_LEVELS = 0; // Binary tree for the elaborated way count.
`endif
    parameter int IIDX_W = `PRISM_ICACHE_IIDX_W; // Manifest: log2 of the number of sets.
    parameter int IWAYS = `PRISM_ICACHE_IWAYS; // Manifest: lines per set.
    parameter int ILINE_BYTES = `PRISM_ICACHE_ILINE_BYTES; // Manifest: bytes per line, whole 64-bit beats.
    localparam int IBYT_W = $clog2(ILINE_BYTES); // Address bits below the set index.
    localparam int ITAG_W = 32 - IIDX_W - IBYT_W;
    // The registered fabric request bit doubles as the controller state.
    typedef enum logic {ICACHE_READY = 1'b0, ICACHE_FILL = 1'b1} icache_state_t;
endpackage
`endif
