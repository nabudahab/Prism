// Included in the SoC bench after PRISM_PROFILE_TILE names the measured tile.
// Pre-edge observations preserve same-edge pipeline, retirement and bus state.
`define PRISM_PROFILE_CORE `PRISM_PROFILE_TILE.core
`define PRISM_PROFILE_DATA `PRISM_PROFILE_TILE.data
`define PRISM_PROFILE_FETCH `PRISM_PROFILE_TILE.fetch
    import performance_profile_pkg::*;
    wire [cause_count-1:0] active;
    wire [wait_count-1:0] downstream;
    wire retires = `PRISM_PROFILE_CORE.retire_fire && !`PRISM_PROFILE_CORE.retirement_reporter.stopped;
    wire issues = `PRISM_PROFILE_CORE.idex_action == core_uarch_pkg::STAGE_LOAD;
    wire data_pending = `PRISM_PROFILE_CORE.data_request_active &&
        !`PRISM_PROFILE_DATA.hit && !`PRISM_PROFILE_DATA.access_fault;
    wire data_mmio = `PRISM_PROFILE_DATA.address inside {[memory_map_pkg::MMIO_BASE:memory_map_pkg::MMIO_LAST]};
    wire beat_mmio = `PRISM_PROFILE_BUS.data_address inside {[memory_map_pkg::MMIO_BASE:memory_map_pkg::MMIO_LAST]};
    wire lock_wait = `PRISM_PROFILE_CORE.atomic_hold && `PRISM_PROFILE_DATA.lock_wait;
    wire redirects = `PRISM_PROFILE_CORE.front_end_squash || `PRISM_PROFILE_CORE.trap_request_valid ||
        `PRISM_PROFILE_CORE.mret_request_valid;
    // A detached clean can run alongside useful instructions. Count a fence
    // blocker only when maintenance prevents a transfer or trap entry.
    wire fence_blocked = `PRISM_PROFILE_CORE.fence_i_in_ex || `PRISM_PROFILE_CORE.fence_i_in_mem ||
        `PRISM_PROFILE_CORE.fence_hold_ex || (`PRISM_PROFILE_CORE.fence_pending &&
        (`PRISM_PROFILE_CORE.decode_system || `PRISM_PROFILE_CORE.memory_trap || `PRISM_PROFILE_CORE.irq_hold));
    logic recovering;

    // A redirect owns the younger slots until the first target-path packet
    // enters EX. A higher-priority redirect restarts that interval.
    always_ff @(posedge `PRISM_PROFILE_TILE.clk or negedge `PRISM_PROFILE_TILE.n_rst) begin
        if (!`PRISM_PROFILE_TILE.n_rst) begin
            recovering <= 1'b0;
        end
        else if (redirects) begin
            recovering <= 1'b1;
        end
        else if (issues) begin
            recovering <= 1'b0;
        end
    end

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

    assign active[retiring] = 1'b0; // The collector accounts for retirement separately.
    assign active[fence] = fence_blocked;
    assign active[mmio] = data_pending && data_mmio;
    assign active[data_access] = (data_pending && !data_mmio) || lock_wait;
    assign active[atomic_execution] = `PRISM_PROFILE_CORE.atomic_hold && !data_pending && !lock_wait;
    assign active[divide] = `PRISM_PROFILE_CORE.divide_hold;
    assign active[recovery] = redirects || recovering || `PRISM_PROFILE_CORE.mret_hold ||
        `PRISM_PROFILE_CORE.irq_hold || `PRISM_PROFILE_CORE.exmem_exception.valid;
    assign active[dependency] = `PRISM_PROFILE_CORE.ifid_r.valid &&
        (`PRISM_PROFILE_CORE.hif.interlock || `PRISM_PROFILE_CORE.decode_csr_wait);
    assign active[fetch] = `PRISM_PROFILE_FETCH.read_enable &&
        ((!`PRISM_PROFILE_FETCH.hit && !`PRISM_PROFILE_FETCH.access_fault) ||
         (`PRISM_PROFILE_FETCH.hit && `PRISM_PROFILE_CORE.straddle_start));
    assign active[sleep] = `PRISM_PROFILE_CORE.wfi_hold;
    assign active[unknown] = 1'b0;

    assign downstream[instruction_beat_wait] = `PRISM_PROFILE_BUS.instruction_read && `PRISM_PROFILE_BUS.instruction_wait;
    assign downstream[data_beat_wait] = (`PRISM_PROFILE_BUS.data_read || `PRISM_PROFILE_BUS.data_write) &&
        `PRISM_PROFILE_BUS.data_wait && !beat_mmio;
    assign downstream[mmio_beat_wait] = (`PRISM_PROFILE_BUS.data_read || `PRISM_PROFILE_BUS.data_write) &&
        `PRISM_PROFILE_BUS.data_wait && beat_mmio;
    assign downstream[line_lock_wait] = lock_wait;
    assign downstream[data_clean_wait] = `PRISM_PROFILE_DATA.clean && !`PRISM_PROFILE_DATA.clean_done;

    // Shadow the four packet registers. A tag belongs to an empty slot and
    // moves only when its consumer advances. A blocked occupied stage creates
    // a fresh bubble downstream on every edge that its consumer drains.
    bubble_t ifid_gap;
    bubble_t idex_gap;
    bubble_t exmem_gap;
    bubble_t memwb_gap;
    int unsigned edge_number = 0;
    wire flush_all = `PRISM_PROFILE_CORE.trap_request_valid || `PRISM_PROFILE_CORE.mret_request_valid;
    wire flush_front = flush_all || `PRISM_PROFILE_CORE.front_end_squash ||
        `PRISM_PROFILE_CORE.front_end_stop || `PRISM_PROFILE_CORE.wfi_hold;

    // Count from reset release even before the measurement window opens.
    always @(posedge `PRISM_PROFILE_TILE.clk) begin
        if (`PRISM_PROFILE_TILE.n_rst) begin
            edge_number <= edge_number + 1;
        end
    end

    function automatic bubble_t gap(input cause_t cause, input origin_t stage);
        return '{cause: cause, stage: stage, cycle: edge_number + 1};
    endfunction

    // Check each newly captured tag against the edge that produced it.
    logic [cause_count-1:0] previous_active;

    task automatic check_origin(input bubble_t slot);
        if (slot.cycle == edge_number && slot.cause != unknown) begin
            assert (previous_active[slot.cause])
            else begin
                $fatal(1, "Inactive bubble cause %s at %s cycle %0d", slot.cause.name(), slot.stage.name(), slot.cycle);
            end
        end
    endtask

    always @(posedge `PRISM_PROFILE_TILE.clk) begin
        if (`PRISM_PROFILE_TILE.n_rst) begin
            check_origin(ifid_gap);
            check_origin(idex_gap);
            check_origin(exmem_gap);
            check_origin(memwb_gap);
            previous_active <= active;
        end
    end

    function automatic cause_t front_cause();
        if (flush_all || `PRISM_PROFILE_CORE.redirect_ex || `PRISM_PROFILE_CORE.mret_hold) begin
            return recovery;
        end
        if (`PRISM_PROFILE_CORE.fence_i_in_ex || `PRISM_PROFILE_CORE.fence_i_in_mem) begin
            return fence;
        end
        if (`PRISM_PROFILE_CORE.wfi_hold) begin
            return sleep;
        end
        if (active[fetch]) begin
            return fetch;
        end
        return unknown;
    endfunction

    function automatic cause_t memory_cause();
        if (`PRISM_PROFILE_CORE.fence_i_in_mem || (`PRISM_PROFILE_CORE.memory_trap &&
            `PRISM_PROFILE_CORE.fence_pending)) begin
            return fence;
        end
        if (`PRISM_PROFILE_CORE.exmem_exception.valid) begin
            return recovery;
        end
        for (int i = int'(store_queue_wait); i <= int'(atomic_execution); i++) begin
            if (active[i]) begin
                return cause_t'(i);
            end
        end
        return unknown;
    endfunction

    always_ff @(posedge `PRISM_PROFILE_TILE.clk or negedge `PRISM_PROFILE_TILE.n_rst) begin
        if (!`PRISM_PROFILE_TILE.n_rst) begin
            ifid_gap <= NO_GAP;
            idex_gap <= NO_GAP;
            exmem_gap <= NO_GAP;
            memwb_gap <= NO_GAP;
        end
        else begin
            // An empty IF/ID can stay empty while EX consumes its bubble.
            // The next failed fetch then owns a different slot.
            if (`PRISM_PROFILE_CORE.ifid_action == core_uarch_pkg::STAGE_LOAD) begin
                ifid_gap <= NO_GAP;
            end
            else if (`PRISM_PROFILE_CORE.ifid_action == core_uarch_pkg::STAGE_INVALIDATE ||
                (!`PRISM_PROFILE_CORE.ifid_r.valid && `PRISM_PROFILE_CORE.ex_ready)) begin
                ifid_gap <= gap(front_cause(), ORIGIN_IF);
            end

            if (`PRISM_PROFILE_CORE.idex_action == core_uarch_pkg::STAGE_LOAD) begin
                idex_gap <= NO_GAP;
            end
            else if (`PRISM_PROFILE_CORE.idex_action == core_uarch_pkg::STAGE_INVALIDATE) begin
                if (flush_front) begin
                    idex_gap <= gap(front_cause(), ORIGIN_ID);
                end
                else if (`PRISM_PROFILE_CORE.ifid_r.valid) begin
                    idex_gap <= gap(fence_blocked ? fence : dependency, ORIGIN_ID);
                end
                else begin
                    idex_gap <= ifid_gap;
                end
            end

            if (`PRISM_PROFILE_CORE.exmem_action == core_uarch_pkg::STAGE_LOAD) begin
                exmem_gap <= NO_GAP;
            end
            else if (`PRISM_PROFILE_CORE.exmem_action == core_uarch_pkg::STAGE_INVALIDATE) begin
                if (flush_all) begin
                    exmem_gap <= gap(recovery, ORIGIN_EX);
                end
                else if (`PRISM_PROFILE_CORE.fence_hold_ex || `PRISM_PROFILE_CORE.fence_i_in_mem ||
                    (`PRISM_PROFILE_CORE.irq_hold && `PRISM_PROFILE_CORE.fence_pending)) begin
                    exmem_gap <= gap(fence, ORIGIN_EX);
                end
                else if (`PRISM_PROFILE_CORE.irq_hold) begin
                    exmem_gap <= gap(recovery, ORIGIN_EX);
                end
                else if (`PRISM_PROFILE_CORE.divide_hold) begin
                    exmem_gap <= gap(divide, ORIGIN_EX);
                end
                else begin
                    exmem_gap <= idex_gap;
                end
            end

            // WB drains every cycle, including while MEM holds a request.
            if (`PRISM_PROFILE_CORE.memwb_action == core_uarch_pkg::STAGE_LOAD) begin
                memwb_gap <= NO_GAP;
            end
            else if (`PRISM_PROFILE_CORE.exmem_r.valid) begin
                memwb_gap <= gap(memory_cause(), ORIGIN_MEM);
            end
            else begin
                memwb_gap <= exmem_gap;
            end
        end
    end

    performance_profile #(.APPLICATION(PROFILE_APPLICATION), .TRACK_BUBBLES(1)) sampler (
        .clk(`PRISM_PROFILE_TILE.clk), .n_rst(`PRISM_PROFILE_TILE.n_rst),
        .bubble(memwb_gap), .retire(retires), .issue(issues),
        .terminal(retires && `PRISM_PROFILE_CORE.retirement_reporter.terminal_wfi),
        .retire_pc(`PRISM_PROFILE_CORE.memwb_r.instruction.pc),
        .issue_pc(`PRISM_PROFILE_CORE.ifid_r.instruction.pc), .fetch_pc(`PRISM_PROFILE_CORE.pc),
        .active(active), .downstream(downstream), .queue_probe(queue_probe), .queue_enabled(queue_enabled),
        .finish_requested(profile_finish_requested), .finish_on_completion(profile_finish_on_completion),
        .published(profile_published)
    );
`undef PRISM_PROFILE_CORE
`undef PRISM_PROFILE_DATA
`undef PRISM_PROFILE_FETCH
