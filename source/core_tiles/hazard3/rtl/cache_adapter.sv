`include "tile_selection.vh"
`include "ahb5_pkg.vh"
`include "icache_if.vh"
`include "dcache_if.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"

// AHB phase capture and local reservations precede the selected cache blocks.
// Both channels use clk and asynchronous active-low n_rst. The CPU raises
// fence_d_vld for FENCE or fence_i_vld for FENCE.I, never both, and holds it
// until the edge with fence_rdy, which completes that fence. FENCE cleans data;
// FENCE.I cleans data and then invalidates instructions. The CPU issues no load
// or store while it holds a request. fence_rdy is high without a request. It
// falls in the cycle a request rises, before the next edge, and stays low until
// that maintenance finishes. It is then high for one cycle. A request in the
// next cycle is another fence, with its own maintenance.
// coherent follows coherent_bus_if.vh alongside the data channel of cache_bus.
// The data port locks the line of each exclusive (dcache_if.vh) and holds the
// lock after an exclusive read for at most HOLD_CYCLES cycles while the
// paired exclusive write is awaited; a fence or halt ends that hold.
module cache_adapter #(
    parameter int HOLD_CYCLES = 0
)(
    input logic clk,
    input logic n_rst,
    input ahb5_pkg::ahb_request_t instruction,
    input ahb5_pkg::ahb_request_t data,
    output ahb5_pkg::ahb_response_t instruction_response,
    output ahb5_pkg::ahb_response_t data_response,
    input logic fence_i_vld,
    input logic fence_d_vld,
    output logic fence_rdy,
    input logic halted,
    output logic flushed,
    cache_fabric_if cache_bus,
    coherent_bus_if.cache coherent
);
    import core_memory_pkg::*;
    icache_if fetch();
    dcache_if access();
    cache_fabric_if pending();
    logic [7:0] fetch_mask;
    logic data_prepared; // The enabled access, or the next one, has taken its probe.
    logic data_active;
    logic data_prepare;
    logic [31:0] data_prepare_address;
    logic [2:0] data_prepare_size; // HSIZE
    access_size_t prepare_access_size;
    logic late_probe;
    logic access_enabled;
    logic [2:0] byte_offset;
    logic [7:0] access_mask;
    logic [63:0] store_payload;

    // CLEAN waits for any older data phase, INVALIDATE drains fetches, and
    // RELEASE drops both requests for an edge. READY lasts one cycle, so a
    // back-to-back fence starts from IDLE with its own clean.
    typedef enum logic [2:0] {IDLE, CLEAN, INVALIDATE, RELEASE, READY} fence_state_t;
    fence_state_t fence_state;

    ahb_to_blocking fetch_port (
        .clk(clk), .n_rst(n_rst), .request(instruction), .response(instruction_response),
        .prepare(), .prepare_address(), .prepare_size(),
        .read(pending.instruction_read), .write(), .address(pending.instruction_address),
        .write_data(), .mask(fetch_mask), .read_data(pending.instruction_data),
        .wait_request(pending.instruction_wait), .error(pending.instruction_error),
        .lock(), .lock_wait(1'b0), .snooped(1'b0), .snooped_address(32'b0), .release_lock(1'b0)
    );
    ahb_to_blocking #(.EXCLUSIVES(1), .HOLD_CYCLES(HOLD_CYCLES)) data_port (
        .clk(clk), .n_rst(n_rst), .request(data), .response(data_response),
        .prepare(data_prepare), .prepare_address(data_prepare_address), .prepare_size(data_prepare_size),
        .read(pending.data_read), .write(pending.data_write), .address(pending.data_address),
        .write_data(pending.data_write_data), .mask(pending.data_mask),
        .read_data(pending.data_read_data), .wait_request(pending.data_wait), .error(pending.data_error),
        .lock(access.lock), .lock_wait(access.lock_wait), .snooped(access.snooped),
        .snooped_address(access.snooped_address), .release_lock(fence_i_vld || fence_d_vld || halted)
    );
    `PRISM_ICACHE_MODULE instruction_cache(clk, n_rst, fetch, cache_bus);
    `PRISM_DCACHE_MODULE data_cache(clk, n_rst, access, cache_bus, coherent);

    // The AHB bridge selects a word from a 64-bit beat. Replication preserves
    // that selection while the instruction cache supplies the addressed word.
    assign fetch.read_enable = pending.instruction_read;
    assign fetch.defer_ready = 1'b0;
    assign fetch.address = pending.instruction_address | (fetch_mask[4] || fetch_mask[6] ? 32'd4 : 32'd0);
    assign pending.instruction_data = {2{fetch.read_data}};
    assign pending.instruction_wait = !(fetch.hit || fetch.access_fault);
    assign pending.instruction_error = fetch.access_fault;
    assign fetch.invalidate = fence_state == INVALIDATE;
    assign access.defer_ready = 1'b0;
    assign access.access_id = 1'b0;
    assign access.next_enable = 1'b0;
    assign access.next_write = 1'b0;
    assign access.next_address = '0;
    assign access.next_size = core_memory_pkg::ACCESS_WORD;
    assign access.next_write_data = '0;

    // Convert AHB byte lanes to the core/cache contract's low-packed payload.
    // The bridge admits only naturally aligned byte, halfword and word masks.
    always_comb begin
        casez (pending.data_mask)
            8'b???????1: begin
                byte_offset = 3'd0;
            end

            8'b??????10: begin
                byte_offset = 3'd1;
            end

            8'b?????100: begin
                byte_offset = 3'd2;
            end

            8'b????1000: begin
                byte_offset = 3'd3;
            end

            8'b???10000: begin
                byte_offset = 3'd4;
            end

            8'b??100000: begin
                byte_offset = 3'd5;
            end

            8'b?1000000: begin
                byte_offset = 3'd6;
            end

            default: begin
                byte_offset = 3'd7;
            end
        endcase
        case (access_mask)
            8'h01: begin
                access.size = ACCESS_BYTE;
            end

            8'h03: begin
                access.size = ACCESS_HALF;
            end

            default: begin
                access.size = ACCESS_WORD;
            end
        endcase
        case (data_prepare_size)
            3'd0: begin
                prepare_access_size = ACCESS_BYTE;
            end

            3'd1: begin
                prepare_access_size = ACCESS_HALF;
            end

            default: begin
                prepare_access_size = ACCESS_WORD;
            end
        endcase
    end

    assign access_mask = pending.data_mask >> byte_offset;
    assign store_payload = pending.data_write_data >> (8 * byte_offset);
    assign data_active = pending.data_read || pending.data_write;
    assign access.address = pending.data_address | {29'b0, byte_offset};
    // The bridge's announcement is the probe, so an access starts enabled. An
    // access that starts unprepared, because maintenance withheld its
    // announcement, spends its first cycle on its own probe. The bridge
    // admits only aligned accesses, so the announced HADDR equals the access
    // byte address that access.address rebuilds from the mask.
    assign late_probe = data_active && !data_prepared;
    assign access.probe_accept = late_probe || (data_prepare && !access.clean && !access.halt);
    assign access.probe_address = late_probe ? access.address : data_prepare_address;
    assign access.probe_size = late_probe ? access.size : prepare_access_size;
    assign access.read_enable = pending.data_read && data_prepared;
    assign access.write_enable = pending.data_write && data_prepared;
    assign access_enabled = access.read_enable || access.write_enable;
    assign access.write_data = store_payload[31:0];
    assign pending.data_read_data = {32'b0, access.read_data} << (8 * byte_offset);
    assign pending.data_wait = !(access.hit || access.access_fault);
    assign pending.data_error = access.access_fault;
    assign access.clean = fence_state == CLEAN && !data_active;
    assign access.halt = halted && !data_active;
    // A breakpoint hides a fence's request, but the CPU still waits for
    // fence_rdy before it takes the breakpoint. Ready must be high then.
    assign fence_rdy = fence_state == READY || !(fence_i_vld || fence_d_vld);
    assign flushed = access.flushed && !pending.instruction_read &&
        !pending.data_read && !pending.data_write && !cache_bus.instruction_read &&
        !cache_bus.data_read && !cache_bus.data_write;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            data_prepared <= 1'b0;
            fence_state <= IDLE;
        end
        else begin
            // A probe takes effect on an edge without an enabled access, or
            // on the enabled access's hit edge (dcache_if.vh). A fault edge
            // ignores it; the bridge then accepts no address until ERROR_LAST.
            if (data_active && !pending.data_wait) begin
                data_prepared <= access.probe_accept && access.hit;
            end
            else if (access.probe_accept && !access_enabled) begin
                data_prepared <= 1'b1;
            end
            case (fence_state)
                IDLE: begin
                    if (fence_i_vld || fence_d_vld) begin
                        fence_state <= CLEAN;
                    end
                end

                CLEAN: begin
                    if (access.clean_done) begin
                        fence_state <= fence_i_vld ? INVALIDATE : RELEASE;
                    end
                end

                INVALIDATE: begin
                    if (fetch.invalidate_done) begin
                        fence_state <= RELEASE;
                    end
                end

                RELEASE: begin
                    fence_state <= READY;
                end

                READY: begin
                    fence_state <= IDLE;
                end

                default: begin
                    fence_state <= IDLE;
                end
            endcase
        end
    end
endmodule
