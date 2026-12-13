// Singlecycle holds one PC from fetch through retirement. Attribute the
// probe and response to that access, and AMO sequencing to the gap between them.
`define PRISM_PROFILE_CORE `PRISM_PROFILE_TILE.core
`define PRISM_PROFILE_DATA `PRISM_PROFILE_TILE.data
    import performance_profile_pkg::*;
    wire [cause_count-1:0] active;
    wire [wait_count-1:0] downstream;
    wire retires = `PRISM_PROFILE_CORE.retire;
    wire fence_blocked = `PRISM_PROFILE_CORE.fence_request && !retires;
    wire lock_wait = `PRISM_PROFILE_DATA.lock && `PRISM_PROFILE_DATA.lock_wait;
    wire data_pending = (`PRISM_PROFILE_DATA.read_enable || `PRISM_PROFILE_DATA.write_enable) &&
        !`PRISM_PROFILE_DATA.hit && !`PRISM_PROFILE_DATA.access_fault;
    wire memory_hold = `PRISM_PROFILE_CORE.access_allowed && `PRISM_PROFILE_CORE.memory_access && !retires;
    wire atomic_step = memory_hold && `PRISM_PROFILE_CORE.locked_atomic && !lock_wait && !data_pending;
    wire io_access = `PRISM_PROFILE_CORE.access_address inside {[memory_map_pkg::MMIO_BASE:memory_map_pkg::MMIO_LAST]};
`include "system_tb_performance_waits.svh"
    assign active[retiring] = 1'b0;
    assign active[fence] = fence_blocked;
    assign active[mmio] = memory_hold && io_access;
    assign active[data_access] = memory_hold && !io_access && !atomic_step;
    assign active[atomic_execution] = atomic_step;
    assign active[multiply] = 1'b0;
    assign active[divide] = 1'b0;
    assign active[recovery] = `PRISM_PROFILE_CORE.csrfif.trap_enter;
    assign active[dependency] = 1'b0;
    assign active[fetch] = `PRISM_PROFILE_TILE.fetch.read_enable && !`PRISM_PROFILE_CORE.instruction_valid &&
        !`PRISM_PROFILE_TILE.fetch.access_fault;
    assign active[sleep] = `PRISM_PROFILE_CORE.sleeping;
    assign active[microcode] = 1'b0;
    assign active[unknown] = 1'b0;

    performance_profile #(.HART(PROFILE_HART), .APPLICATION(PROFILE_APPLICATION)) sampler (
        .clk(`PRISM_PROFILE_TILE.clk), .n_rst(`PRISM_PROFILE_TILE.n_rst),
        .bubble(NO_GAP), .retire(retires), .issue(retires),
        .terminal(retires && `PRISM_PROFILE_CORE.verification_wfi_stop),
        .retire_pc(`PRISM_PROFILE_CORE.pc), .issue_pc(`PRISM_PROFILE_CORE.pc),
        .fetch_pc(`PRISM_PROFILE_TILE.fetch.address),
        .active(active), .downstream(downstream), .queue_probe(queue_probe), .queue_enabled(queue_enabled),
        .finish_requested(profile_finish_requested), .finish_on_completion(profile_finish_on_completion),
        .reference_window(profile_window[0]), .window(profile_window[PROFILE_HART]),
        .published(profile_published[PROFILE_HART])
    );
`undef PRISM_PROFILE_CORE
`undef PRISM_PROFILE_DATA
