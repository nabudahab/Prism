`ifndef MEMORY_BUS_PKG_VH
`define MEMORY_BUS_PKG_VH
`include "riscv_pkg.vh"

// Shared memory transfer widths, byte enables and memory-port operations.
package memory_bus_pkg;
    import riscv_pkg::*;
    // Connected cache/fabric/target RTL uses fixed 64-bit beats and 8-byte lanes.
    localparam int BEAT_W = 64;
    localparam int BEAT_BYTES = BEAT_W / 8;
    typedef logic [BEAT_W-1:0] beat_t;
    typedef logic [BEAT_BYTES-1:0] byte_mask_t;
    typedef enum logic [1:0] {
        MEMORY_READ,
        MEMORY_WRITE,
        MEMORY_FETCH,
        MEMORY_INVALID // Reserved encoding. The router returns an error.
    } memory_operation_t;

    // Cached beats are eight-byte aligned and always transfer all byte lanes.
    // Store only the varying address bits; alignment/mask constants need no flops.
    typedef logic [31:3] cache_beat_address_t;

    // Registered cache outputs to the combinational single-hart arbiter.
    typedef struct packed {
        logic read;
        cache_beat_address_t address;
    } icache_request_t;
endpackage
`endif // MEMORY_BUS_PKG_VH
