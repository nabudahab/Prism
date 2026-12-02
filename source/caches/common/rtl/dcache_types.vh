// Included inside each D-cache package after its geometry parameters.
typedef struct packed {
    logic [DTAG_W-1:0] tag;
    logic [DIDX_W-1:0] idx;
    logic [DBLK_W-1:0] woff;
    logic [DBYT_W-1:0] boff;
} daddr_t;
// LOW/HIGH transfer the two beats of one line. FLUSH scans dirty ways;
// CLEAN holds maintenance completion until the request is released. UPGRADE
// waits for sole ownership of a resident line; only a coherent cache enters
// it. WB_READ waits for a synchronous victim read; only a cache with
// synchronous line storage enters it.
typedef enum logic [3:0] {
    DCACHE_IDLE,
    DCACHE_WB_LOW,
    DCACHE_WB_HIGH,
    DCACHE_FILL_LOW,
    DCACHE_FILL_HIGH,
    DCACHE_FLUSH,
    DCACHE_CLEAN,
    DCACHE_UPGRADE,
    DCACHE_WB_READ
} dcache_state_t;
