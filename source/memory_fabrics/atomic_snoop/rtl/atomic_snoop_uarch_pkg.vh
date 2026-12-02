`ifndef ATOMIC_SNOOP_UARCH_PKG_VH
`define ATOMIC_SNOOP_UARCH_PKG_VH
`include "fabric_config.vh"

// Selects FROM_MEMORY unless the build defines the macro to FROM_PEER.
`ifndef PRISM_FABRIC_CLEAN_LINE_SOURCE
`define PRISM_FABRIC_CLEAN_LINE_SOURCE FROM_MEMORY
`endif

`ifndef PRISM_FABRIC_REGISTERED_REQUEST
`define PRISM_FABRIC_REGISTERED_REQUEST 1'b0
`endif
`ifndef PRISM_FABRIC_REGISTERED_RESPONSE
`define PRISM_FABRIC_REGISTERED_RESPONSE 1'b1
`endif

// Policy choices of atomic_snoop_bus.sv.
package atomic_snoop_uarch_pkg;
    // Where a requested line comes from when other caches hold it clean. A
    // MODIFIED line always comes from its holder: memory is stale.
    typedef enum logic {
        FROM_MEMORY, // Read it from memory; holders only change state.
        FROM_PEER    // The lowest-numbered holder supplies it; memory stays idle.
    } clean_line_source_t;

    // Transaction a requester asks the bus to run. The line transactions carry
    // LINE_BEATS beats, low beat first; BUS_UPGRADE carries none and the
    // uncached and snooped transactions carry one. Line-allocating caches
    // issue the line transactions; COHERENT_NONE tile beats and bus masters
    // use uncached or snooped transactions according to their address.
    typedef enum logic [3:0] {
        BUS_IDLE,           // No request.
        BUS_READ,           // BusRd: load miss; peers keep or become SHARED.
        BUS_READ_EXCLUSIVE, // BusRdX: store miss; peers become INVALID.
        BUS_UPGRADE,        // BusUpgr: store hit on SHARED; peers become INVALID.
        BUS_WRITEBACK,      // A MODIFIED line returns to memory; peers are not snooped.
        BUS_UNCACHED_READ,  // One masked beat outside the cacheable regions.
        BUS_UNCACHED_WRITE,
        BUS_SNOOPED_READ,   // One masked beat of a cacheable line; holders keep or become SHARED.
        BUS_SNOOPED_WRITE   // One masked beat of a cacheable line; holders become INVALID.
    } bus_request_t;

    parameter clean_line_source_t CLEAN_LINE_SOURCE = `PRISM_FABRIC_CLEAN_LINE_SOURCE;
    parameter bit REGISTERED_REQUEST = `PRISM_FABRIC_REGISTERED_REQUEST;
    parameter bit REGISTERED_RESPONSE = `PRISM_FABRIC_REGISTERED_RESPONSE;
endpackage
`endif
