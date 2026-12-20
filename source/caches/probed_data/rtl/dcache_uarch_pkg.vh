`ifndef DCACHE_UARCH_PKG_VH
`define DCACHE_UARCH_PKG_VH
`include "riscv_pkg.vh"
`include "cache_replacement_pkg.vh"
`include "coherence_pkg.vh"
`include "dcache_config.vh"
package dcache_uarch_pkg;
`include "coherent_dcache_types.vh"
    parameter int STORE_QUEUE_SIZE = `PRISM_DCACHE_STORE_QUEUE_SIZE; // Zero removes the store queue.
endpackage
`endif
