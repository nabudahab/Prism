// The core probe supplies the data port, pending access, lock and fence
// conditions. The selected cache owns the queue's blocking predicate.
`ifdef PRISM_SLOT0_PROBE_STORE_QUEUE
`ifdef PRISM_SLOT0_DCACHE
`define PRISM_PROFILE_CACHE `PRISM_PROFILE_TILE.`PRISM_SLOT0_DCACHE
`include "store_queue_performance_probe.svh"
`undef PRISM_PROFILE_CACHE
`else
    $error("A store queue probe requires the data cache instance path");
`endif
`else
    wire queue_probe = 1'b0;
    wire queue_enabled = 1'b0;
    assign active[store_queue_wait] = 1'b0;
`endif

    wire beat_mmio = `PRISM_PROFILE_BUS.data_address inside {[memory_map_pkg::MMIO_BASE:memory_map_pkg::MMIO_LAST]};
    assign downstream[instruction_beat_wait] = `PRISM_PROFILE_BUS.instruction_read && `PRISM_PROFILE_BUS.instruction_wait;
    assign downstream[data_beat_wait] = (`PRISM_PROFILE_BUS.data_read || `PRISM_PROFILE_BUS.data_write) &&
        `PRISM_PROFILE_BUS.data_wait && !beat_mmio;
    assign downstream[mmio_beat_wait] = (`PRISM_PROFILE_BUS.data_read || `PRISM_PROFILE_BUS.data_write) &&
        `PRISM_PROFILE_BUS.data_wait && beat_mmio;
    assign downstream[line_lock_wait] = lock_wait;
    assign downstream[data_clean_wait] = `PRISM_PROFILE_DATA.clean && !`PRISM_PROFILE_DATA.clean_done;
