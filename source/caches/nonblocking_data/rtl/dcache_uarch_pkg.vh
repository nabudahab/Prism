`ifndef DCACHE_UARCH_PKG_VH
`define DCACHE_UARCH_PKG_VH
`include "riscv_pkg.vh"
`include "cache_replacement_pkg.vh"
`include "coherence_pkg.vh"
`include "dcache_config.vh"
package dcache_uarch_pkg;
`include "coherent_dcache_types.vh"
    parameter int WRITE_BUFFERS = `PRISM_DCACHE_WRITE_BUFFERS; // Waiting victims: dirty lines and clean-eviction notices.
endpackage
`endif
