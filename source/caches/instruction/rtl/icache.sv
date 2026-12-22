`ifndef ICACHE
`define ICACHE

`include "riscv_pkg.vh"
`include "icache_uarch_pkg.vh"
`include "cache_replacement_pkg.vh"
`include "memory_bus_pkg.vh"
`include "cache_fabric_if.vh"
`include "icache_if.vh"

// Instruction cache with 2**INDEX_W sets of WAYS lines of LINE_BYTES bytes. The
// parameters default to the manifest geometry in icache_uarch_pkg; WAYS is a
// power of two up to 8 and LINE_BYTES a power of two of at least one 64-bit
// beat. Each hit supplies the addressed 32-bit word and its whole 64-bit beat;
// the core assembles instructions that cross a word boundary.
// One line transfers at a time, its beats in address order, and lookups
// continue meanwhile. The line enters the cache whole on its last beat, in an
// invalid way or else the way the configured policy picks on that edge. A miss
// starts its transfer on the next edge, or on the last edge of the transfer
// ahead of it. With defer_ready, up to two misses leave the port (icache_if.vh)
// and complete from the line buffer, the first in the cycle after its last beat.
// With defer_ready, a lookup of that line one cycle after its last beat also
// leaves the port and completes two cycles later, when gem5's fill latency
// makes the line readable.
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
    localparam int BEAT_INDEX_W = BEATS > 1 ? $clog2(BEATS) : 1;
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

    typedef logic [31:OFFSET_W] line_t;
    typedef logic [BEAT_INDEX_W-1:0] beat_index_t;

    // A miss that left the port.
    typedef struct packed {
        logic valid;
        logic [31:3] address; // the beat it asked for
        logic done; // its line is in the buffer, or failed
        logic fault;
        logic delay; // a done slot completes a cycle later
    } slot_t;

    function automatic line_t line_of(input logic [31:3] address);
        return line_t'(address >> (OFFSET_W - 3));
    endfunction

    function automatic beat_index_t beat_of(input logic [31:3] address);
        return beat_index_t'(word_t'(address) & word_t'(BEATS - 1));
    endfunction

    // Validity masks unwritten storage. The memories read without a clock, so a
    // hit adds no fetch-stage delay.
    logic [WAYS-1:0][TAG_W-1:0] way_tag; // Tag of each way at index.
    beat_t [WAYS-1:0][BEATS-1:0] way_line; // Line of each way at index.
    logic [SETS-1:0] line_valid[WAYS];
    (* DONT_TOUCH = "true" *) icache_request_t memory_request_r;
    icache_state_t state;
    beat_t [BEATS-1:0] line_buffer; // the line in transfer, held until the next one's beats arrive
    beat_t [BEATS-1:0] arriving_line; // line_buffer with this cycle's beat
    slot_t [1:0] slots; // oldest first
    slot_t [1:0] slots_next;
    line_t fill_line;
    beat_index_t fill_beat;
    logic [INDEX_W-1:0] fill_index;
    logic [WAY_W-1:0] victim_way; // way the arriving line replaces
    logic last_beat; // The refill beat in progress is the line's last.
    logic beat_done;
    logic fill_done; // the last beat arrives
    logic fill_error;
    logic fill_ends;
    logic [INDEX_W-1:0] index;
    logic [WAYS-1:0] way_hit;
    logic [WAY_W-1:0] hit_way;
    logic hit;
    logic lookup; // the port's access is looked up
    logic resident; // its line is in the cache
    logic just_filled; // a line entered the cache on the last edge
    logic settling; // the port asks for that line and can take it later
    beat_t hit_beat;
    logic fault_valid; // A failed refill is retained until another enabled line lookup or invalidation.
    line_t fault_line; // Line associated with the retained fault.
    logic fault_matches; // The current fetch selects the retained failed line.

    // Hold a failed refill response until its requester can consume it. A
    // redirected fetch at another line must never inherit a stale error.
    assign lookup = fetch.read_enable && !fetch.invalidate;
    assign fault_matches = fault_valid && fault_line == line_of(fetch.address[31:3]);
    assign fetch.access_fault = lookup && fault_matches;

    // The request bit also encodes busy state. Resident tags are unique within
    // a set, so at most one way hits.
    assign state = icache_state_t'(memory_request_r.read);
    assign index = fetch.address[OFFSET_W +: INDEX_W];
    always_comb begin : compare_tags
        hit_way = '0;
        for (int way = 0; way < WAYS; way++) begin
            way_hit[way] = line_valid[way][index] && way_tag[way] == fetch.address[31 -: TAG_W];
            if (way_hit[way]) begin
                hit_way |= WAY_W'(way);
            end
        end
    end
    assign hit = |way_hit;
    assign resident = lookup && hit && !fault_matches;
    // While slots[1] is free no transfer follows the last one yet, so
    // fill_line and line_buffer still hold the line that just entered.
    assign settling = just_filled && line_of(fetch.address[31:3]) == fill_line && fetch.defer_ready && !slots[1].valid;
    assign fetch.hit = resident && !settling;
    assign fetch.deferred = lookup && !fault_matches && fetch.defer_ready && !slots[1].valid && (!hit || settling);

    // A hit is combinational from the indexed tags and valid bits; address[2]
    // selects one word of the addressed beat. The datapath consumes this data
    // only with hit; prediction may inspect the unqualified bank output in parallel.
    assign hit_beat = way_line[hit_way][beat_of(fetch.address[31:3])];
    assign fetch.read_data = fetch.address[2] ? hit_beat[63:32] : hit_beat[31:0];
    assign fetch.read_beat = hit_beat;

    // The oldest deferred miss completes once its line has arrived.
    assign fetch.completion = slots[0].valid && slots[0].done && !slots[0].delay;
    assign fetch.completion_fault = slots[0].fault;
    assign fetch.completion_beat = line_buffer[beat_of(slots[0].address)];

    assign cache_bus.instruction_read = memory_request_r.read;
    assign cache_bus.instruction_address = {memory_request_r.address, 3'b0};
    assign fill_line = line_of(memory_request_r.address);
    assign fill_beat = beat_of(memory_request_r.address);
    assign fill_index = fill_line[OFFSET_W +: INDEX_W];
    assign last_beat = fill_beat == beat_index_t'(BEATS - 1);
    assign beat_done = state == ICACHE_FILL && !cache_bus.instruction_wait;
    assign fill_error = beat_done && cache_bus.instruction_error;
    assign fill_done = beat_done && !cache_bus.instruction_error && last_beat;
    assign fill_ends = fill_error || fill_done || (beat_done && fetch.invalidate);

    always_comb begin
        arriving_line = line_buffer;
        arriving_line[fill_beat] = cache_bus.instruction_data;
    end

    // Slots after this edge: the completed one leaves, a deferred miss enters,
    // and an ending transfer answers every slot that waits for its line.
    logic fill_claimed; // a slot takes the ending transfer's result

    always_comb begin : next_slots
        logic [1:0] answered;
        slot_t arrival;
        slots_next = slots;
        if (fetch.completion) begin
            slots_next[0] = slots[1];
            slots_next[1] = '0;
        end

        slots_next[0].delay = 1'b0;
        slots_next[1].delay = 1'b0;
        arrival = '{valid: 1'b1, address: fetch.address[31:3], done: settling, fault: 1'b0, delay: settling};
        if (fetch.deferred) begin
            if (slots_next[0].valid) begin
                slots_next[1] = arrival;
            end
            else begin
                slots_next[0] = arrival;
            end
        end

        for (int slot = 0; slot < 2; slot++) begin
            answered[slot] = fill_ends && slots_next[slot].valid && !slots_next[slot].done &&
                line_of(slots_next[slot].address) == fill_line;
            if (answered[slot]) begin
                slots_next[slot].done = 1'b1;
                slots_next[slot].fault = fill_error;
            end
        end
        fill_claimed = |answered;
    end

    // The next transfer: the oldest slot still waiting, else the miss the port
    // holds. It can start on the edge that ends the one before.
    logic wanted;
    logic [31:3] wanted_address;

    always_comb begin : pick_miss
        wanted = lookup && !hit && !fault_matches && !fetch.defer_ready &&
            !(state == ICACHE_FILL && line_of(fetch.address[31:3]) == fill_line);
        wanted_address = fetch.address[31:3];
        for (int slot = 1; slot >= 0; slot--) begin
            if (slots_next[slot].valid && !slots_next[slot].done) begin
                wanted = 1'b1;
                wanted_address = slots_next[slot].address;
            end
        end
    end

    // Replacement takes one update per cycle. A hit on the edge that installs a
    // line updates the policy one cycle later, unless it hit the replaced way.
    logic [WAYS-1:0] valid_ways;
    logic touch_waits;
    logic [INDEX_W-1:0] touch_index;
    logic [WAY_W-1:0] touch_way;
    update_t update_kind;
    logic [INDEX_W-1:0] update_index;
    logic [WAY_W-1:0] update_way;

    for (genvar way = 0; way < WAYS; way++) begin : validity
        assign valid_ways[way] = line_valid[way][fill_index];
    end

    always_comb begin
        update_kind = IDLE;
        update_index = index;
        update_way = hit_way;
        if (state == ICACHE_READY && fetch.invalidate && !fetch.invalidate_done) begin
            update_kind = INVALIDATE_ALL;
        end
        else if (fill_done && !fetch.invalidate) begin
            update_kind = INSERT;
            update_index = fill_index;
            update_way = victim_way;
        end
        else if (touch_waits) begin
            update_kind = TOUCH;
            update_index = touch_index;
            update_way = touch_way;
        end
        else if (resident) begin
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
        .lookup_set(fill_index),
        .valid_ways(valid_ways),
        .victim_way(victim_way),
        .update_kind(update_kind),
        .update_set(update_index),
        .update_way(update_way)
    );

    always_ff @(posedge clk) begin : refill_storage
        if (beat_done) begin
            line_buffer <= arriving_line;
        end
    end

    // The last beat of a refill writes the whole line and its tag.
    for (genvar way = 0; way < WAYS; way++) begin : storage
        logic write_line;

        assign write_line = fill_done && victim_way == WAY_W'(way);

        lut_ram #(
            .WIDTH(8 * LINE_BYTES),
            .ADDRESS_WIDTH(INDEX_W)
        ) lines (
            .clk(clk),
            .write_enable(write_line),
            .write_address(fill_index),
            .write_data(arriving_line),
            .read_address(index),
            .read_data(way_line[way])
        );

        lut_ram #(
            .WIDTH(TAG_W),
            .ADDRESS_WIDTH(INDEX_W)
        ) tags (
            .clk(clk),
            .write_enable(write_line),
            .write_address(fill_index),
            .write_data(fill_line[31 -: TAG_W]),
            .read_address(index),
            .read_data(way_tag[way])
        );
    end

    // READY launches a miss or clears the cache for an invalidation. FILL holds
    // each beat through wait, also after a redirect. An invalidation ends the
    // refill after the current beat and is handled on the next READY edge, so no
    // older refill can revalidate a line after invalidate_done.
    always_ff @(posedge clk or negedge n_rst) begin : cache_registers
        if (!n_rst) begin
            line_valid <= '{default: '0};
            memory_request_r <= '0;
            slots <= '0;
            just_filled <= 1'b0;
            touch_waits <= 1'b0;
            touch_index <= '0;
            touch_way <= '0;
            fault_valid <= 1'b0;
            fault_line <= '0;
            fetch.invalidate_done <= 1'b0;
        end
        else begin
            slots <= slots_next;
            just_filled <= fill_done && !fetch.invalidate;
            touch_waits <= resident && (touch_waits ||
                (fill_done && !(index == fill_index && hit_way == victim_way)));
            touch_index <= index;
            touch_way <= hit_way;
            if (!fetch.invalidate) begin
                fetch.invalidate_done <= 1'b0;
            end

            // Leaving the failed request releases its response, even when the
            // new address hits. A later retry must refill.
            if (lookup && !fault_matches) begin
                fault_valid <= 1'b0;
            end

            // Failed refills must never become valid cache lines.
            if (fill_error && !fill_claimed) begin
                fault_valid <= 1'b1;
                fault_line <= fill_line;
            end

            if (state == ICACHE_READY || fill_ends) begin
                memory_request_r.read <= wanted && !fetch.invalidate;
                if (wanted) begin
                    memory_request_r.address <= wanted_address & ~cache_beat_address_t'(BEATS - 1);
                end
            end
            else if (BEATS > 1 && beat_done) begin
                // A one-beat line ends with its only beat. The constant removes its adder.
                memory_request_r.address <= memory_request_r.address + 1'b1;
            end

            if (fill_done && !fetch.invalidate) begin
                line_valid[victim_way][fill_index] <= 1'b1;
            end
            else if (state == ICACHE_READY && fetch.invalidate) begin
                // Acknowledge only after clearing all valid/fault state;
                // keep acknowledgement high until invalidate is released.
                line_valid <= '{default: '0};
                fault_valid <= 1'b0;
                fetch.invalidate_done <= 1'b1;
            end
        end
    end
endmodule
`endif
