`ifndef ICACHE
`define ICACHE

`include "riscv_pkg.vh"
`include "icache_uarch_pkg.vh"
`include "cache_replacement_pkg.vh"
`include "memory_bus_pkg.vh"
`include "cache_fabric_if.vh"
`include "icache_if.vh"

// Instruction cache with 2**INDEX_W sets of WAYS lines of LINE_BYTES bytes and
// one outstanding refill. The parameters default to the manifest geometry in
// icache_uarch_pkg; WAYS is a power of two up to 8 and LINE_BYTES a power of
// two of at least one 64-bit beat. Each hit supplies the addressed 32-bit word
// and its whole 64-bit beat; the core assembles instructions that cross a word
// boundary. A refill reads the line's beats in address order and installs the
// line on its last beat. A miss prefers an invalid way before consulting the
// configured policy.
// Requests complete on rising clk edges. Asynchronous active-low n_rst
// invalidates lines and cancels the refill. Invalidation drains the refill's
// current beat before acknowledging a clean view.
module icache #(
    parameter int INDEX_W = icache_uarch_pkg::IIDX_W,
    parameter int WAYS = icache_uarch_pkg::IWAYS,
    parameter int LINE_BYTES = icache_uarch_pkg::ILINE_BYTES
) (
    input logic clk,
    input logic n_rst,
    icache_if.cache fetch,
    cache_fabric_if.icache cache_bus
);
    import riscv_pkg::*;
    import icache_uarch_pkg::icache_state_t;
    import icache_uarch_pkg::ICACHE_READY;
    import icache_uarch_pkg::ICACHE_FILL;
    import cache_replacement_pkg::*;
    import memory_bus_pkg::*;

    localparam int SETS = 1 << INDEX_W;
    localparam int OFFSET_W = $clog2(LINE_BYTES); // Address bits below the set index.
    localparam int TAG_W = 32 - INDEX_W - OFFSET_W;
    localparam int BEATS = LINE_BYTES / BEAT_BYTES;
    localparam int DATA_INDEX_W = INDEX_W + OFFSET_W - 3; // Set and beat within the line.
    localparam int WAY_W = WAYS > 1 ? $clog2(WAYS) : 1;

    if (INDEX_W < 1 || TAG_W < 1) begin : invalid_index
        $error("I-cache INDEX_W=%0d with %0d-byte lines leaves no tag bit", INDEX_W, LINE_BYTES);
    end
    if (WAYS < 1 || WAYS > MAX_WAYS || (WAYS & (WAYS - 1)) != 0) begin : invalid_ways
        $error("I-cache WAYS=%0d must be a power of two up to %0d", WAYS, MAX_WAYS);
    end
    if (LINE_BYTES < BEAT_BYTES || (LINE_BYTES & (LINE_BYTES - 1)) != 0) begin : invalid_line
        $error("I-cache LINE_BYTES=%0d must be a power of two of at least %0d", LINE_BYTES, BEAT_BYTES);
    end

    // Validity masks unwritten storage. The memories read without a clock, so a
    // hit adds no fetch-stage delay.
    logic [WAYS-1:0][TAG_W-1:0] way_tag; // Tag of each way at index.
    beat_t [WAYS-1:0] way_beat; // Fetched beat of each way at index.
    logic [SETS-1:0] line_valid[WAYS];
    (* DONT_TOUCH = "true" *) icache_request_t memory_request_r;
    icache_state_t state;
    word_t fill_address; // Saved refill beat; fetch.address may redirect while it waits.
    logic [INDEX_W-1:0] fill_index;
    logic [WAY_W-1:0] fill_way; // Way the refill replaces; loads when a miss is captured.
    logic last_beat; // The refill beat in progress is the line's last.
    logic [INDEX_W-1:0] index;
    logic [WAYS-1:0] way_hit;
    logic [WAY_W-1:0] hit_way;
    logic hit;
    logic [WAY_W-1:0] victim_way; // Way a miss at index replaces.
    beat_t hit_beat;
    logic fault_valid; // A failed refill is retained until another enabled line lookup or invalidation.
    logic [31:OFFSET_W] fault_address; // Line associated with the retained fault.
    logic fault_matches; // The current fetch selects the retained failed line.
    assign fault_matches = fault_valid && fault_address == fetch.address[31:OFFSET_W];

    // Hold a failed refill response until its requester can consume it. A
    // redirected fetch at another line must never inherit a stale error.
    assign fetch.access_fault = state == ICACHE_READY && !fetch.invalidate && fetch.read_enable && fault_matches;

    // The request bit also encodes busy state. Read only the current PC's
    // word; a pending refill keeps its saved address across a fetch redirect.
    // Resident tags are unique within a set, so at most one way hits.
    assign state = icache_state_t'(memory_request_r.read);
    assign index = fetch.address[OFFSET_W +: INDEX_W];
    always_comb begin : lookup
        hit_way = '0;
        for (int way = 0; way < WAYS; way++) begin
            way_hit[way] = line_valid[way][index] && way_tag[way] == fetch.address[31 -: TAG_W];
            if (way_hit[way]) begin
                hit_way |= WAY_W'(way);
            end
        end
    end
    assign hit = |way_hit;
    assign fetch.hit = state == ICACHE_READY && !fetch.invalidate && fetch.read_enable && hit && !fault_matches;

    // A hit is combinational from the indexed tags and valid bits; address[2]
    // selects one word of the addressed beat. The datapath consumes this data
    // only with hit; prediction may inspect the unqualified bank output in parallel.
    assign hit_beat = way_beat[hit_way];
    assign fetch.read_data = fetch.address[2] ? hit_beat[63:32] : hit_beat[31:0];
    assign fetch.read_beat = hit_beat;

    logic [WAYS-1:0] valid_ways;
    for (genvar way = 0; way < WAYS; way++) begin : validity
        assign valid_ways[way] = line_valid[way][index];
    end

    // A redirect can leave the saved refill without a subsequent hit.
    // Record the installation on its own last beat at the saved index.
    wire fill_success = state == ICACHE_FILL && !cache_bus.instruction_wait && !cache_bus.instruction_error;
    wire first_beat = (word_t'(memory_request_r.address) & word_t'(BEATS - 1)) == 0;
    update_t update_kind;
    always_comb begin
        update_kind = IDLE;
        if (state == ICACHE_READY && fetch.invalidate && !fetch.invalidate_done) begin
            update_kind = INVALIDATE_ALL;
        end
        else if (fill_success && last_beat && !fetch.invalidate) begin
            update_kind = INSERT;
        end
        else if (fill_success && first_beat && !last_beat && line_valid[fill_way][fill_index]) begin
            // The first overwritten row invalidates the victim even if a later beat fails.
            update_kind = INVALIDATE;
        end
        else if (fetch.hit) begin
            update_kind = TOUCH;
        end
    end

    cache_replacement #(
        .INDEX_W(INDEX_W),
        .WAYS(WAYS),
        .POLICY(icache_uarch_pkg::POLICY),
        .LEVELS(WAYS == icache_uarch_pkg::IWAYS ? icache_uarch_pkg::PLRU_LEVELS : 0),
        .SEED(icache_uarch_pkg::RANDOM_SEED)
    ) replacement (
        .clk(clk),
        .n_rst(n_rst),
        .lookup_set(index),
        .valid_ways(valid_ways),
        .victim_way(victim_way),
        .update_kind(update_kind),
        .update_set(state == ICACHE_FILL ? fill_index : index),
        .update_way(state == ICACHE_FILL ? fill_way : hit_way)
    );

    assign fill_address = {memory_request_r.address, 3'b0};
    assign fill_index = fill_address[OFFSET_W +: INDEX_W];
    assign last_beat = (word_t'(memory_request_r.address) & word_t'(BEATS - 1)) == word_t'(BEATS - 1);
    assign cache_bus.instruction_read = memory_request_r.read;
    assign cache_bus.instruction_address = fill_address;

    // Each successful beat writes its row; the last also writes the tag.
    for (genvar way = 0; way < WAYS; way++) begin : storage
        logic write_beat;

        assign write_beat = fill_success && fill_way == WAY_W'(way);

        // Lines are indexed by {set, beat}.
        lut_ram #(
            .WIDTH(64),
            .ADDRESS_WIDTH(DATA_INDEX_W)
        ) lines (
            .clk(clk),
            .write_enable(write_beat),
            .write_address(fill_address[3 +: DATA_INDEX_W]),
            .write_data(cache_bus.instruction_data),
            .read_address(fetch.address[3 +: DATA_INDEX_W]),
            .read_data(way_beat[way])
        );

        lut_ram #(
            .WIDTH(TAG_W),
            .ADDRESS_WIDTH(INDEX_W)
        ) tags (
            .clk(clk),
            .write_enable(write_beat && last_beat),
            .write_address(fill_index),
            .write_data(fill_address[31 -: TAG_W]),
            .read_address(index),
            .read_data(way_tag[way])
        );
    end

    always_ff @(posedge clk or negedge n_rst) begin : cache_registers
        if (!n_rst) begin
            line_valid <= '{default: '0};
            memory_request_r <= '0;
            fill_way <= '0;
            fault_valid <= 1'b0;
            fault_address <= '0;
            fetch.invalidate_done <= 1'b0;
        end
        else begin
            if (!fetch.invalidate) begin
                fetch.invalidate_done <= 1'b0;
            end
            case (state)
                // Serve a resident hit, invalidate all lines for fence.i, or
                // capture one miss as the stable fabric request for the line's first beat.
                ICACHE_READY: begin
                    // Leaving the failed request releases its response, even
                    // when the new address hits. A later retry must refill.
                    if (fetch.invalidate) begin
                        // Acknowledge only after clearing all valid/fault state;
                        // keep acknowledgement high until invalidate is released.
                        line_valid <= '{default: '0};
                        fault_valid <= 1'b0;
                        fetch.invalidate_done <= 1'b1;
                    end
                    else if (fetch.read_enable && !fault_matches) begin
                        fault_valid <= 1'b0;
                    end
                    if (!fetch.invalidate && fetch.read_enable && !hit && !fault_matches) begin
                        memory_request_r.address <= fetch.address[31:3] & ~cache_beat_address_t'(BEATS - 1);
                        memory_request_r.read <= 1'b1;
                        fill_way <= victim_way;
                    end
                end

                // Finish the saved beat even after a fetch redirect, then
                // request the next beat of the line. Pending invalidation ends
                // the refill after the current beat and is handled on the next
                // READY edge, so no older refill can revalidate a line after
                // invalidate_done.
                ICACHE_FILL: begin
                    if (!cache_bus.instruction_wait) begin
                        if (cache_bus.instruction_error) begin
                            // Failed refills must never become valid cache lines.
                            // A failure after the first beat finds the line already invalid.
                            fault_valid <= 1'b1;
                            fault_address <= fill_address[31:OFFSET_W];
                            memory_request_r.read <= 1'b0;
                        end
                        else begin
                            for (int way = 0; way < WAYS; way++) begin
                                if (fill_way == WAY_W'(way)) begin
                                    // An earlier beat overwrites the replaced line's data.
                                    line_valid[way][fill_index] <= last_beat;
                                end
                            end
                            fault_valid <= 1'b0;
                            if (last_beat || fetch.invalidate) begin
                                memory_request_r.read <= 1'b0;
                            end
                            else begin
                                memory_request_r.address <= memory_request_r.address + 1'b1;
                            end
                        end
                    end
                end
            endcase
        end
    end
endmodule
`endif
