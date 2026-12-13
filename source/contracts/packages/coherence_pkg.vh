`ifndef COHERENCE_PKG_VH
`define COHERENCE_PKG_VH
`include "memory_bus_pkg.vh"
`include "coherence_config.vh"

// Line-state, transaction and snoop vocabulary shared by coherent caches and
// the buses that connect them (coherent_bus_if.vh).
package coherence_pkg;
    // Every participant in a coherent domain uses this line size for
    // transactions, snoops and locks.
    localparam int LINE_BYTES = `PRISM_COHERENCE_LINE_BYTES;
    localparam int LINE_BEATS = LINE_BYTES / memory_bus_pkg::BEAT_BYTES;
    localparam int LINE_OFFSET_W = $clog2(LINE_BYTES);
    localparam int LINE_BEAT_W = LINE_BEATS > 1 ? $clog2(LINE_BEATS) : 1;
    typedef logic [LINE_BEAT_W-1:0] line_beat_t;

    function automatic line_beat_t line_beat(input riscv_pkg::word_t address);
        return line_beat_t'((address & riscv_pkg::word_t'(LINE_BYTES - 1)) >> $clog2(memory_bus_pkg::BEAT_BYTES));
    endfunction

    // Line states a coherent cache uses. Both protocols share the bus
    // transactions; the choice sets only the clean state of a line this cache
    // holds alone, so caches using either protocol can share one bus.
    typedef enum logic {
        MSI, // A load fill installs SHARED; EXCLUSIVE never occurs.
        MESI // A load fill installs EXCLUSIVE when no other cache holds the line.
    } coherence_protocol_t;

    // MESI line state, held per cache frame. When the bus is idle, SHARED
    // and EXCLUSIVE copies match memory. A dirty snoop updates it after lookup.
    typedef enum logic [1:0] {
        INVALID = 2'b00,   // No data; the tag is meaningless.
        SHARED = 2'b01,    // Clean; other caches may also hold the line.
        EXCLUSIVE = 2'b10, // Clean; no other cache holds the line.
        MODIFIED = 2'b11   // Dirty; this cache holds the only current copy.
    } cache_state_t;

    // Qualifies the accompanying cache_fabric_if data beat. UPGRADE is the
    // sole request without a data beat; its address still names the line.
    typedef enum logic [2:0] {
        COHERENT_NONE = 3'b000, // Uncached beat or idle data channel.
        COHERENT_READ, // BusRd: peers keep or become SHARED.
        COHERENT_READ_EXCLUSIVE, // BusRdX: peers become INVALID.
        COHERENT_WRITEBACK, // A MODIFIED line returns to memory.
        COHERENT_UPGRADE // BusUpgr: invalidate peers before a resident store.
    } coherent_request_t;

    // What the bus tells every cache other than the requester.
    typedef enum logic [1:0] {
        SNOOP_NONE,
        SNOOP_READ,        // Another requester reads the line: report it and keep it SHARED.
        SNOOP_INVALIDATE,  // Another requester takes ownership or writes: report the line and drop it.
        SNOOP_WRITE_FAILED // The memory write of the line this cache supplied failed.
    } snoop_command_t;

    // A snooped cache's report of the line before the command takes effect.
    // Values increase with ownership, so the maximum of several reports names
    // the strongest holder.
    typedef enum logic [1:0] {
        SNOOP_PENDING, // Lookup not finished; the bus keeps the command.
        SNOOP_MISS,    // INVALID or absent.
        SNOOP_CLEAN,   // SHARED or EXCLUSIVE.
        SNOOP_DIRTY    // MODIFIED: only this cache can supply the line.
    } snoop_response_t;
endpackage
`endif
