// The SoC testbench reads the pinned CPU through the two-port wrapper.
// x_instr_ret drives minstret in X. A blocked X can lose a retirement
// immediately, even though an older transfer still occupies M.
`define PRISM_PROFILE_CORE `PRISM_PROFILE_TILE.core.core.core
`define PRISM_PROFILE_DATA `PRISM_PROFILE_TILE.caches.access
    import performance_profile_pkg::*;
    wire [cause_count-1:0] active;
    wire [wait_count-1:0] downstream;
    wire retires = `PRISM_PROFILE_CORE.x_instr_ret;
    wire terminal_wfi = `PRISM_PROFILE_TILE.core.finish_on_wfi && retires &&
        `PRISM_PROFILE_CORE.d_sleep_wfi && !(|`PRISM_PROFILE_CORE.csr_u.mie);
    wire starved = `PRISM_PROFILE_CORE.d_starved;
    wire fence_blocked = `PRISM_PROFILE_CORE.x_stall_on_fence;
    wire lock_wait = `PRISM_PROFILE_DATA.lock && `PRISM_PROFILE_DATA.lock_wait;
    wire data_pending = `PRISM_PROFILE_TILE.caches.data_active && `PRISM_PROFILE_TILE.caches.pending.data_wait;

    // AHB permits the next address during the preceding data phase.
    // Keep the accepted address and edge until its response arrives.
    int unsigned edge_number = 0;
    int unsigned address_cycle;
    logic address_mmio;
    wire address_wait = `PRISM_PROFILE_CORE.bus_aph_req_d && !`PRISM_PROFILE_CORE.bus_aph_ready_d;
    // AMOs keep both transfers in X. Odd phases wait for read or write data.
    wire amo_wait = `PRISM_PROFILE_CORE.x_stall_on_amo && `PRISM_PROFILE_CORE.x_amo_phase[0] &&
        !`PRISM_PROFILE_CORE.bus_dph_ready_d;
    wire response_wait = `PRISM_PROFILE_CORE.m_bus_stall || amo_wait;
    wire request_mmio = `PRISM_PROFILE_CORE.bus_haddr_d inside {[memory_map_pkg::MMIO_BASE:memory_map_pkg::MMIO_LAST]};
    wire data_wait = response_wait || address_wait;
    wire data_mmio = response_wait ? address_mmio : request_mmio;

    // An accepted redirect can leave the instruction register empty until
    // the first target instruction is available. A locked jump can remain
    // in X while the frontend is already fetching its target.
    int unsigned redirect_cycle;
    wire refilling = starved && redirect_cycle != 0;
    wire trap_wait = `PRISM_PROFILE_CORE.m_trap_enter_soon || `PRISM_PROFILE_CORE.m_trap_enter_vld ||
        (|`PRISM_PROFILE_CORE.df_cir_use && !retires);
    wire jump_wait = `PRISM_PROFILE_CORE.x_jump_req && !`PRISM_PROFILE_CORE.f_jump_rdy;

    always @(posedge `PRISM_PROFILE_TILE.clk) begin
        if (`PRISM_PROFILE_TILE.n_rst) begin
            edge_number <= edge_number + 1;
        end
    end

    always_ff @(posedge `PRISM_PROFILE_TILE.clk or negedge `PRISM_PROFILE_TILE.n_rst) begin
        if (!`PRISM_PROFILE_TILE.n_rst) begin
            address_cycle <= 0;
            address_mmio <= 1'b0;
            redirect_cycle <= 0;
        end
        else begin
            if (`PRISM_PROFILE_CORE.bus_aph_req_d && `PRISM_PROFILE_CORE.bus_aph_ready_d) begin
                address_cycle <= edge_number + 1;
                address_mmio <= request_mmio;
            end
            if (`PRISM_PROFILE_CORE.f_jump_now) begin
                redirect_cycle <= edge_number + 1;
            end
            else if (!starved && !`PRISM_PROFILE_CORE.x_stall) begin
                redirect_cycle <= 0;
            end
        end
    end

`include "system_tb_performance_waits.svh"

    assign active[retiring] = 1'b0;
    assign active[fence] = fence_blocked;
    assign active[mmio] = data_wait && data_mmio;
    assign active[data_access] = (data_wait && !data_mmio) || lock_wait;
    assign active[atomic_execution] = `PRISM_PROFILE_CORE.x_stall_on_amo ||
        `PRISM_PROFILE_CORE.x_stall_on_exclusive_overlap;
    // The pinned core encodes MUL variants with bit 2 clear and DIV/REM with it set.
    assign active[multiply] = `PRISM_PROFILE_CORE.x_stall_muldiv && !`PRISM_PROFILE_CORE.d_mulop[2];
    assign active[divide] = `PRISM_PROFILE_CORE.x_stall_muldiv && `PRISM_PROFILE_CORE.d_mulop[2];
    assign active[recovery] = trap_wait || jump_wait || refilling || `PRISM_PROFILE_CORE.f_jump_now;
    assign active[dependency] = `PRISM_PROFILE_CORE.x_stall_on_raw;
    assign active[fetch] = starved;
    assign active[sleep] = (`PRISM_PROFILE_CORE.xm_sleep_wfi || `PRISM_PROFILE_CORE.xm_sleep_block) &&
        !`PRISM_PROFILE_CORE.m_sleep_stall_release;
    assign active[microcode] = !starved && !`PRISM_PROFILE_CORE.x_stall && `PRISM_PROFILE_CORE.d_no_pc_increment;
    assign active[unknown] = 1'b0;

    // An older M hold prevents all X progress. A RAW interlock in turn
    // prevents a dependent divide or atomic operation from starting.
    function automatic bubble_t origin();
        int unsigned now;
        cause_t transfer;
        now = edge_number + 1;
        transfer = data_mmio ? mmio : data_access;
        if (retires) begin
            return NO_GAP;
        end
        if (active[sleep]) begin
            return '{sleep, ORIGIN_MEM, now};
        end
        if (active[store_queue_wait] && data_pending) begin
            return '{store_queue_wait, ORIGIN_MEM, now};
        end
        if (response_wait) begin
            return '{transfer, ORIGIN_EX, address_cycle};
        end
        if (trap_wait) begin
            return '{recovery, ORIGIN_EX, now};
        end
        if (fence_blocked) begin
            return '{fence, ORIGIN_EX, now};
        end
        if (active[dependency]) begin
            return '{dependency, ORIGIN_EX, now};
        end
        if (address_wait) begin
            return '{transfer, ORIGIN_EX, now};
        end
        if (lock_wait) begin
            return '{data_access, ORIGIN_MEM, now};
        end
        if (active[atomic_execution]) begin
            return '{atomic_execution, ORIGIN_EX, now};
        end
        if (active[multiply]) begin
            return '{multiply, ORIGIN_EX, now};
        end
        if (active[divide]) begin
            return '{divide, ORIGIN_EX, now};
        end
        if (jump_wait) begin
            return '{recovery, ORIGIN_EX, now};
        end
        if (active[microcode]) begin
            return '{microcode, ORIGIN_EX, now};
        end
        if (refilling) begin
            return '{recovery, ORIGIN_EX, redirect_cycle};
        end
        if (starved) begin
            return '{fetch, ORIGIN_IF, now};
        end
        return NO_GAP;
    endfunction

    bubble_t bubble;
    always_comb begin
        bubble = origin();
    end

    performance_profile #(.HART(PROFILE_HART), .APPLICATION(PROFILE_APPLICATION), .TRACK_BUBBLES(1), .DIRECT_ORIGINS(1)) sampler (
        .clk(`PRISM_PROFILE_TILE.clk), .n_rst(`PRISM_PROFILE_TILE.n_rst),
        .bubble(bubble), .retire(retires), .issue(retires), .terminal(terminal_wfi),
        .retire_pc(`PRISM_PROFILE_CORE.d_pc), .issue_pc(`PRISM_PROFILE_CORE.d_pc),
        .fetch_pc(`PRISM_PROFILE_CORE.bus_haddr_i),
        .active(active), .downstream(downstream), .queue_probe(queue_probe), .queue_enabled(queue_enabled),
        .finish_requested(profile_finish_requested), .finish_on_completion(profile_finish_on_completion),
        .reference_window(profile_window[0]), .window(profile_window[PROFILE_HART]),
        .published(profile_published[PROFILE_HART])
    );
`undef PRISM_PROFILE_CORE
`undef PRISM_PROFILE_DATA
