`ifndef DCACHE
`define DCACHE

`include "riscv_pkg.vh"
`include "memory_map_pkg.vh"
`include "memory_bus_pkg.vh"
`include "dcache_uarch_pkg.vh"
`include "cache_replacement_pkg.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "dcache_if.vh"

// Blocking write-back/write-allocate D-cache: 2**INDEX_W sets of WAYS lines of
// LINE_BYTES bytes. The parameters default to the manifest geometry in
// dcache_uarch_pkg; WAYS is a power of two up to 8 and LINE_BYTES a power of
// two of at least one 64-bit beat. A line moves as LINE_BYTES / 8 beats in
// address order; a miss prefers an invalid way before using the configured policy.
// Live tag lookup completes warm accesses in one cycle. clk/n_rst clock and
// asynchronously clear state; clean/halt request dirty-line maintenance.
// Hart and fabric handshakes are defined in dcache_if.vh/cache_fabric_if.vh.
// The coherence sideband drives an idle request and snoop answers for the
// private fabric, and carries the hart's line lock.
module dcache #(
    parameter int INDEX_W = dcache_uarch_pkg::DIDX_W,
    parameter int WAYS = dcache_uarch_pkg::DWAYS,
    parameter int LINE_BYTES = dcache_uarch_pkg::DLINE_BYTES
) (
    input logic clk,
    input logic n_rst,
    dcache_if.cache dcache,
    cache_fabric_if.dcache cache_bus,
    coherent_bus_if.cache coherence
);
    assign coherence.request = coherence_pkg::COHERENT_NONE;
    assign coherence.snoop_response = coherence_pkg::SNOOP_MISS;
    assign coherence.snoop_line = '0;
    import riscv_pkg::*;
    import dcache_uarch_pkg::dcache_state_t;
    import dcache_uarch_pkg::DCACHE_IDLE;
    import dcache_uarch_pkg::DCACHE_WB_LOW;
    import dcache_uarch_pkg::DCACHE_WB_HIGH;
    import dcache_uarch_pkg::DCACHE_FILL_LOW;
    import dcache_uarch_pkg::DCACHE_FILL_HIGH;
    import dcache_uarch_pkg::DCACHE_FLUSH;
    import dcache_uarch_pkg::DCACHE_CLEAN;
    import cache_replacement_pkg::*;
    import core_memory_pkg::*;
    import memory_bus_pkg::*;

    localparam int NUM_SETS = 1 << INDEX_W;
    localparam int OFFSET_W = $clog2(LINE_BYTES); // Address bits below the set index.
    localparam int WORD_OFFSET_W = OFFSET_W - 2;
    localparam int TAG_W = 32 - INDEX_W - OFFSET_W;
    localparam int WORDS = LINE_BYTES / 4;
    localparam int BEATS = LINE_BYTES / BEAT_BYTES;
    localparam int BEAT_INDEX_W = BEATS > 1 ? $clog2(BEATS) : 1;
    localparam int WAY_W = WAYS > 1 ? $clog2(WAYS) : 1;
    // A line's first beat: LOW when more beats follow, otherwise HIGH, the last.
    localparam dcache_state_t FIRST_WB = BEATS > 1 ? DCACHE_WB_LOW : DCACHE_WB_HIGH;
    localparam dcache_state_t FIRST_FILL = BEATS > 1 ? DCACHE_FILL_LOW : DCACHE_FILL_HIGH;

    typedef struct packed {
        logic [TAG_W-1:0] tag;
        logic [INDEX_W-1:0] idx;
        logic [WORD_OFFSET_W-1:0] woff;
        logic [1:0] boff;
    } daddr_t;
    typedef struct packed {
        logic valid;
        logic dirty;
        logic [TAG_W-1:0] tag;
        word_t [WORDS-1:0] data;
    } dline_t;
    typedef struct packed {
        dline_t [WAYS-1:0] frames;
    } dcache_set_t;

    // Line lock and snoop report (dcache_if.vh, coherent_bus_if.vh). This
    // cache queues no stores, so lock_wait rises on the edge after the
    // locked write completes, and the lock ends with it or when the hart
    // drops lock. A lock starts only after a cycle with none in progress.
    logic lock_active; // coherence.lock
    logic lock_granted; // The bus holds the line for this lock.
    logic locked_written; // This lock's write has completed to the hart.
    logic lock_ending; // The lock ends on this edge.
    word_t lock_address_r;
    logic snooped_r;
    word_t snooped_address_r;
    assign lock_ending = lock_active && (!dcache.lock || locked_written);

    always_ff @(posedge clk or negedge n_rst) begin : line_lock
        if (!n_rst) begin
            lock_active <= 1'b0;
            lock_granted <= 1'b0;
            locked_written <= 1'b0;
            lock_address_r <= '0;
            snooped_r <= 1'b0;
            snooped_address_r <= '0;
        end
        else begin
            if (!lock_active) begin
                if (dcache.lock) begin
                    lock_active <= 1'b1;
                    lock_address_r <= dcache.address;
                end
            end
            else if (lock_ending) begin
                lock_active <= 1'b0;
            end
            lock_granted <= lock_active && !lock_ending && !coherence.lock_wait;
            locked_written <= lock_active && !lock_ending &&
                (locked_written || (dcache.lock && dcache.write_enable && dcache.hit));
            snooped_r <= coherence.snoop_command == coherence_pkg::SNOOP_READ ||
                coherence.snoop_command == coherence_pkg::SNOOP_INVALIDATE;
            snooped_address_r <= coherence.snoop_address;
        end
    end
    assign coherence.lock = lock_active;
    assign coherence.lock_address = lock_address_r;
    assign dcache.lock_wait = !lock_granted || locked_written;
    assign dcache.snooped = snooped_r;
    assign dcache.deferred = 1'b0;
    assign dcache.completion = 1'b0;
    assign dcache.completion_id = 1'b0;
    assign dcache.completion_fault = 1'b0;
    assign dcache.completion_data = '0;
    assign dcache.next_hit = 1'b0;
    assign dcache.next_deferred = 1'b0;
    assign dcache.next_read_data = '0;
    assign dcache.snooped_address = snooped_address_r;

    if (INDEX_W < 1 || TAG_W < 1) begin : invalid_geometry
        $error("D-cache INDEX_W=%0d with %0d-byte lines leaves no tag bit", INDEX_W, LINE_BYTES);
    end
    if (WAYS < 1 || WAYS > MAX_WAYS || (WAYS & (WAYS - 1)) != 0) begin : invalid_ways
        $error("D-cache WAYS=%0d must be a power of two up to %0d", WAYS, MAX_WAYS);
    end
    if (LINE_BYTES < BEAT_BYTES || (LINE_BYTES & (LINE_BYTES - 1)) != 0) begin : invalid_line
        $error("D-cache LINE_BYTES=%0d must be a power of two of at least %0d", LINE_BYTES, BEAT_BYTES);
    end
    if ((memory_map_pkg::RAM_BASE % LINE_BYTES) != 0) begin : unaligned_base
        $error("%s: ram_base=%0d: must be a multiple of the %0d-byte D-cache line",
            `PRISM_MEMORY_MAP_SOURCE, memory_map_pkg::RAM_BASE, LINE_BYTES);
    end

    if ((`PRISM_RAM_BYTES % LINE_BYTES) != 0) begin : partial_line
        $error("%s: ram_bytes=%0d: must be a multiple of the %0d-byte D-cache line",
            `PRISM_MEMORY_MAP_SOURCE, `PRISM_RAM_BYTES, LINE_BYTES);
    end

    dcache_set_t [NUM_SETS-1:0] cache;
    // Combinational reads of a variable way go through one of these copies.
    // Vivado 2025.2's Xsim keeps the old value of cache[set].frames[way] when
    // only the way changes.
    dcache_set_t live_set; // the live address's set
    dcache_set_t outgoing_set; // the set of outgoing_line
    dline_t outgoing_line; // the line whose next beat a write-back sends
    dcache_state_t state;
    dcache_state_t next_state;
    daddr_t addr;
    daddr_t probe_addr; // alias of live address; interface probe_* inputs are unused
    daddr_t miss_addr;
    logic [WAY_W-1:0] victim_way; // victim captured when the miss begins
    logic [WAY_W-1:0] next_victim_way;
    logic [WAY_W-1:0] miss_victim; // victim of the live address's set
    logic flushing; // redirects writeback completion back to the flush scan
    logic next_flushing;
    logic [INDEX_W-1:0] flush_idx; // scan set, reset when CLEAN resumes
    logic [INDEX_W-1:0] next_flush_idx;
    logic [WAY_W-1:0] flush_way; // dirty way captured for the current flush writeback
    logic [WAY_W-1:0] next_flush_way;
    logic flush_dirty; // the scanned set holds a dirty way
    logic [WAY_W-1:0] flush_dirty_way; // lowest dirty way of the scanned set
    logic next_flushed;
    logic maintenance;
    logic maintenance_done;
    assign maintenance = dcache.halt || dcache.clean;
    assign dcache.flushed = dcache.halt && maintenance_done;
    assign dcache.clean_done = dcache.clean && !dcache.halt && maintenance_done;
    logic [WAYS-1:0] hit;
    logic [WAYS-1:0] probe_hit;
    logic active;
    logic [WAY_W-1:0] hit_way;
    logic last_beat; // the current transfer is the line's last beat
    logic [BEAT_INDEX_W-1:0] beat; // line beat of the current transfer
    logic is_fill;
    logic is_writeback;
    logic [INDEX_W-1:0] wb_set;
    logic [WAY_W-1:0] wb_way;
    logic [INDEX_W-1:0] outgoing_idx;
    logic [WAY_W-1:0] outgoing_way;
    word_t selected_word;
    word_t shifted_word;
    word_t miss_write_data;
    access_size_t miss_size;
    logic miss_write;
    logic capture_miss;
    logic capture_flush;
    logic request_update;

    // This registered beat is the cache/fabric timing boundary. Its Q outputs
    // hold address, payload and enables stable while the fabric stalls.
    typedef struct packed {
        logic read;
        logic write;
        cache_beat_address_t address;
        beat_t write_data;
        byte_mask_t mask;
    } data_request_t;
    // Kept as memory_request_r_reg* for scripts/vivado/cache_request_boundary.tcl.
    (* DONT_TOUCH = "true" *) data_request_t memory_request_r;
    data_request_t memory_request_n;

    // Compare live address tags and complete a warm access at this edge.
    // The shared contract permits probes; this implementation uses the held request.
    assign hit = probe_hit;
    assign capture_miss = state == DCACHE_IDLE && !maintenance && active && !uncached && !cache_error && !(|hit);

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            miss_addr <= '0;
            miss_write_data <= '0;
            miss_size <= ACCESS_WORD;
            miss_write <= 0;
        end
        else if (capture_miss) begin
            miss_addr <= addr;
            miss_write_data <= dcache.write_data;
            miss_size <= dcache.size;
            miss_write <= dcache.write_enable;
        end
    end

    // Writebacks take the scanned set's dirty ways from the lowest.
    always_comb begin : flush_scan
        flush_dirty = 1'b0;
        flush_dirty_way = '0;
        for (int way = WAYS - 1; way >= 0; way--) begin
            if (cache[flush_idx].frames[way].dirty) begin
                flush_dirty = 1'b1;
                flush_dirty_way = WAY_W'(way);
            end
        end
    end
    assign capture_flush = state == DCACHE_FLUSH && flush_dirty;
    assign request_update = capture_miss || capture_flush ||
        ((is_fill || is_writeback) && !cache_bus.data_wait) || capture_io || accept_io;

    // Uncached accesses share the registered outbound bank. io_pending holds
    // the fabric beat; accept_io captures its data/error and releases it.
    // io_complete pulses on the following cycle to complete the hart access.
    logic uncached;
    logic io_pending;
    logic io_complete;
    logic capture_io;
    logic accept_io;
    logic io_error;
    logic cache_error; // one-cycle refill error pulse, qualified by active
    logic failed_fill; // a refill beat completes with an error
    logic failed_writeback; // a write-back beat completes with an error
    assign failed_fill = is_fill && !cache_bus.data_wait && cache_bus.data_error;
    assign failed_writeback = is_writeback && !cache_bus.data_wait && cache_bus.data_error;
    assign dcache.access_fault = active && (uncached ? io_complete && io_error : cache_error);
    word_t io_read_data;
    beat_t io_shifted;
    byte_mask_t io_mask;
    assign uncached = !memory_map_pkg::is_cacheable(dcache.address);
    assign capture_io = state == DCACHE_IDLE && !maintenance && active &&
        uncached && !io_pending && !io_complete;
    assign accept_io = io_pending && !cache_bus.data_wait;

    // Byte lanes of an uncached access within its 64-bit beat.
    always_comb begin
        case (dcache.size)
            ACCESS_BYTE: begin
                io_mask = 8'h01 << dcache.address[2:0];
            end

            ACCESS_HALF: begin
                io_mask = 8'h03 << dcache.address[2:0];
            end

            default: begin
                io_mask = 8'h0f << dcache.address[2:0];
            end
        endcase
    end
    assign io_shifted = cache_bus.data_read_data >> (8 * dcache.address[2:0]);

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            io_pending <= 0;
            io_complete <= 0;
            io_read_data <= 0;
            io_error <= 0;
        end
        else begin
            io_complete <= accept_io;
            if (accept_io) begin
                io_error <= cache_bus.data_error;
            end

            if (capture_io) begin
                io_pending <= 1;
            end
            else if (accept_io) begin
                io_pending <= 0;
            end

            if (accept_io) begin
                case (dcache.size)
                    ACCESS_BYTE: begin
                        io_read_data <= {24'b0, io_shifted[7:0]};
                    end

                    ACCESS_HALF: begin
                        io_read_data <= {16'b0, io_shifted[15:0]};
                    end

                    default: begin
                        io_read_data <= io_shifted[31:0];
                    end
                endcase
            end
        end
    end

    assign cache_bus.data_read = memory_request_r.read;
    assign cache_bus.data_write = memory_request_r.write;
    assign cache_bus.data_address = {memory_request_r.address, 3'b0};
    assign cache_bus.data_write_data = memory_request_r.write_data;
    assign cache_bus.data_mask = memory_request_r.mask;

    // The registered beat address holds the line beat of the current transfer.
    assign beat = BEATS > 1 ? BEAT_INDEX_W'(memory_request_r.address) : '0;

    always_comb begin : build_memory_request
        daddr_t refill_address;
        dcache_state_t request_state;
        logic [BEAT_INDEX_W-1:0] next_beat;
        logic next_last;
        word_t line_base;

        // Prepare the next beat while memory is busy. Completion gates the
        // output registers, rather than selecting their wide address/data mux.
        line_base = '0;
        next_beat = beat + 1'b1;
        next_last = BEATS == 1 || int'(next_beat) == BEATS - 1;
        case (state)
            DCACHE_IDLE: begin
                request_state = live_set.frames[miss_victim].dirty ? FIRST_WB : FIRST_FILL;
                next_beat = '0;
            end

            DCACHE_FLUSH: begin
                request_state = FIRST_WB;
                next_beat = '0;
            end

            // A failed beat abandons the rest of the line.
            DCACHE_WB_LOW: begin
                if (failed_writeback) begin
                    request_state = flushing ? DCACHE_FLUSH : FIRST_FILL;
                    next_beat = '0;
                end
                else begin
                    request_state = next_last ? DCACHE_WB_HIGH : DCACHE_WB_LOW;
                end
            end

            DCACHE_WB_HIGH: begin
                request_state = flushing ? DCACHE_FLUSH : FIRST_FILL;
                next_beat = '0;
            end

            DCACHE_FILL_LOW: begin
                request_state = next_last ? DCACHE_FILL_HIGH : DCACHE_FILL_LOW;
            end

            DCACHE_FILL_HIGH: begin
                request_state = DCACHE_IDLE;
            end

            default: begin
                request_state = DCACHE_IDLE;
            end
        endcase
        refill_address = capture_miss ? addr : miss_addr;
        memory_request_n = memory_request_r;
        memory_request_n.read = 1'b0;
        memory_request_n.write = 1'b0;
        memory_request_n.mask = '1;

        // Completion captures refill data and launches the next registered
        // beat at the same edge, without response buffers or turnaround states.
        case (request_state)
            DCACHE_FILL_LOW, DCACHE_FILL_HIGH: begin
                line_base = {refill_address.tag, refill_address.idx, OFFSET_W'(0)};
                memory_request_n.read = 1'b1;
                memory_request_n.address = cache_beat_address_t'(line_base >> 3) |
                    cache_beat_address_t'(next_beat);
            end

            DCACHE_WB_LOW, DCACHE_WB_HIGH: begin
                line_base = {outgoing_line.tag, outgoing_idx, OFFSET_W'(0)};
                memory_request_n.write = 1'b1;
                memory_request_n.address = cache_beat_address_t'(line_base >> 3) |
                    cache_beat_address_t'(next_beat);
                memory_request_n.write_data = outgoing_line.data[2 * next_beat +: 2];
            end

            // Idle, scan and terminal states issue nothing.
            default: begin
            end
        endcase
        if (io_pending) begin
            memory_request_n.read = 0;
            memory_request_n.write = 0;
        end

        if (failed_fill) begin
            memory_request_n.read = 0;
            memory_request_n.write = 0;
        end

        if (capture_io) begin
            memory_request_n.read = dcache.read_enable;
            memory_request_n.write = dcache.write_enable;
            memory_request_n.address = dcache.address[31:3];
            memory_request_n.write_data = {32'b0, dcache.write_data} << (8 * dcache.address[2:0]);
            memory_request_n.mask = io_mask;
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin : memory_request_registers
        if (!n_rst) begin
            memory_request_r <= '{read: 1'b0, write: 1'b0, address: '0,
                write_data: '0, mask: '1};
        end
        else begin
            if (request_update) begin
                memory_request_r <= memory_request_n;
            end
        end
    end

    assign addr = daddr_t'(dcache.address);
    assign probe_addr = addr;
    assign active = dcache.read_enable || dcache.write_enable;
    // Resident tags are unique within a set, so at most one way hits.
    always_comb begin : lookup
        hit_way = '0;
        for (int way = 0; way < WAYS; way++) begin
            probe_hit[way] = cache[probe_addr.idx].frames[way].valid &&
                cache[probe_addr.idx].frames[way].tag == probe_addr.tag;
            if (probe_hit[way]) begin
                hit_way |= WAY_W'(way);
            end
        end
    end
    assign live_set = cache[addr.idx];
    assign selected_word = live_set.frames[hit_way].data[addr.woff];
    assign shifted_word = selected_word >> (8 * addr.boff);
    assign is_fill = state == DCACHE_FILL_LOW || state == DCACHE_FILL_HIGH;
    assign is_writeback = state == DCACHE_WB_LOW || state == DCACHE_WB_HIGH;
    assign last_beat = state == DCACHE_FILL_HIGH || state == DCACHE_WB_HIGH;
    assign wb_set = flushing ? flush_idx : miss_addr.idx;
    assign wb_way = flushing ? flush_way : victim_way;
    // The first beat launches before the victim or scan way is captured.
    assign outgoing_idx = capture_miss ? addr.idx : wb_set;
    assign outgoing_way = capture_miss ? miss_victim : (capture_flush ? next_flush_way : wb_way);
    assign outgoing_set = cache[outgoing_idx];
    assign outgoing_line = outgoing_set.frames[outgoing_way];

    function automatic word_t merge_store(input word_t old_word,
            input word_t write_data,
            input access_size_t size,
            input logic [1:0] boff
        );
        word_t mask;
        case (size)
            ACCESS_BYTE: begin
                mask = 32'hff << (8 * boff);
            end

            ACCESS_HALF: begin
                mask = 32'hffff << (8 * boff);
            end

            default: begin
                mask = 32'hffffffff;
            end
        endcase
        return (old_word & ~mask) | ((write_data << (8 * boff)) & mask);
    endfunction

    always_comb begin : cpu_response
        dcache.hit = !maintenance && active && (uncached
            ? io_complete
            : (state == DCACHE_IDLE && (|hit))) && !dcache.access_fault;
        case (dcache.size)
            ACCESS_BYTE: begin
                dcache.read_data = {24'b0, shifted_word[7:0]};
            end

            ACCESS_HALF: begin
                dcache.read_data = {16'b0, shifted_word[15:0]};
            end

            default: begin
                dcache.read_data = selected_word;
            end
        endcase
        if (uncached) begin
            dcache.read_data = io_read_data;
        end
    end

    // IDLE gives maintenance priority over a miss. WB_LOW/HIGH evict a dirty victim
    // before FILL_LOW/HIGH installs its replacement; LOW repeats for each beat
    // before the line's last, which HIGH transfers. Each wait holds that beat.
    // FLUSH scans each set, writes dirty ways and returns to scan the same set;
    // CLEAN holds completion until maintenance is released, then restarts the scan index.
    // A failed write-back drops its line and continues as if it had succeeded.
    // failed_fill overrides every transition and returns to IDLE.
    always_comb begin : controller
        next_state = state;
        next_victim_way = victim_way;
        next_flushing = flushing;
        next_flush_idx = flush_idx;
        next_flush_way = flush_way;
        next_flushed = maintenance_done;
        case (state)
            // A flush starts without accepting a new hart access.
            DCACHE_IDLE: begin
                if (maintenance && !io_pending) begin
                    next_flushing = 1;
                    next_state = DCACHE_FLUSH;
                end
                else if (active && !uncached && !cache_error && !(|hit)) begin
                    next_victim_way = miss_victim;
                    next_state = live_set.frames[miss_victim].dirty ? FIRST_WB : FIRST_FILL;
                end
            end

            // Each earlier beat's completion launches the victim's next beat.
            // A failed beat skips the rest: the line is dropped either way.
            DCACHE_WB_LOW: begin
                if (!cache_bus.data_wait) begin
                    if (cache_bus.data_error) begin
                        next_state = flushing ? DCACHE_FLUSH : FIRST_FILL;
                    end
                    else if (int'(beat) + 2 == BEATS) begin
                        next_state = DCACHE_WB_HIGH;
                    end
                end
            end

            // Completion clears dirty in metadata below: a successful last
            // beat leaves the line clean, a failed one drops it.
            DCACHE_WB_HIGH: begin
                if (!cache_bus.data_wait) begin
                    next_state = flushing ? DCACHE_FLUSH : FIRST_FILL;
                end
            end

            // Earlier beats are stored while the line remains uninstalled.
            DCACHE_FILL_LOW: begin
                if (!cache_bus.data_wait && int'(beat) + 2 == BEATS) begin
                    next_state = DCACHE_FILL_HIGH;
                end
            end

            // The last successful beat installs valid/tag/dirty together.
            DCACHE_FILL_HIGH: begin
                if (!cache_bus.data_wait) begin
                    next_state = DCACHE_IDLE;
                end
            end

            // Write the lowest dirty way; advance only after every way is clean.
            DCACHE_FLUSH: begin
                if (flush_dirty) begin
                    next_flush_way = flush_dirty_way;
                    next_state = FIRST_WB;
                end
                else if (flush_idx == INDEX_W'(NUM_SETS-1)) begin
                    next_flushed = 1;
                    next_state = DCACHE_CLEAN;
                end
                else begin
                    next_flush_idx = flush_idx + 1'b1;
                end
            end

            // Release maintenance to serve another core request.
            DCACHE_CLEAN: begin
                if (!maintenance) begin
                    next_state = DCACHE_IDLE;
                    next_flushing = 0;
                    next_flush_idx = 0;
                    next_flushed = 0;
                end
            end

            default: begin
                next_state = DCACHE_IDLE;
            end
        endcase
        if (failed_fill) begin
            next_state = DCACHE_IDLE;
        end
    end

    // A store miss merges only its addressed bytes into the matching refill
    // word. The last successful beat installs the whole line with dirty set
    // for that store. The held hart request then completes as a cache hit.
    // Fixed destinations below avoid a variable-index next-cache write mux.
    word_t hit_store_word;
    word_t [1:0] fill_words;
    logic fill_complete;
    logic writeback_complete;
    logic store_hit;
    assign hit_store_word = merge_store(selected_word, dcache.write_data, dcache.size, addr.boff);
    assign fill_complete = is_fill && !cache_bus.data_wait && !cache_bus.data_error;
    assign writeback_complete = is_writeback && !cache_bus.data_wait && !cache_bus.data_error && last_beat;
    assign store_hit = dcache.hit && !uncached && dcache.write_enable;
    for (genvar half = 0; half < 2; half++) begin : format_refill
        assign fill_words[half] = miss_write && int'(miss_addr.woff) == 2 * int'(beat) + half
        ? merge_store(cache_bus.data_read_data[32*half +: 32],
            miss_write_data, miss_size, miss_addr.boff)
        : cache_bus.data_read_data[32*half +: 32];
    end

    logic [WAYS-1:0] valid_ways;
    for (genvar way = 0; way < WAYS; way++) begin : validity
        assign valid_ways[way] = cache[addr.idx].frames[way].valid;
    end

    update_t update_kind;
    always_comb begin
        update_kind = IDLE;
        if (failed_fill || failed_writeback) begin
            update_kind = INVALIDATE;
        end
        else if (fill_complete && last_beat) begin
            update_kind = INSERT;
        end
        else if (dcache.hit && !uncached) begin
            update_kind = TOUCH;
        end
    end

    // wb_set and wb_way also select the saved miss during a refill.
    cache_replacement #(
        .INDEX_W(INDEX_W),
        .WAYS(WAYS),
        .POLICY(dcache_uarch_pkg::POLICY),
        .LEVELS(WAYS == dcache_uarch_pkg::DWAYS ? dcache_uarch_pkg::PLRU_LEVELS : 0),
        .SEED(dcache_uarch_pkg::RANDOM_SEED)
    ) replacement (
        .clk(clk),
        .n_rst(n_rst),
        .lookup_set(addr.idx),
        .valid_ways(valid_ways),
        .victim_way(miss_victim),
        .update_kind(update_kind),
        .update_set(update_kind == TOUCH ? addr.idx : wb_set),
        .update_way(update_kind == TOUCH ? hit_way : wb_way)
    );

    for (genvar set_idx = 0; set_idx < NUM_SETS; set_idx++) begin : cache_sets
        for (genvar way = 0; way < WAYS; way++) begin : ways
            wire selected_fill = fill_complete && miss_addr.idx == INDEX_W'(set_idx) && victim_way == WAY_W'(way);
            wire selected_store = store_hit && addr.idx == INDEX_W'(set_idx) && hit_way == WAY_W'(way);

            always_ff @(posedge clk or negedge n_rst) begin : metadata
                if (!n_rst) begin
                    cache[set_idx].frames[way].tag <= '0;
                    cache[set_idx].frames[way].valid <= 1'b0;
                    cache[set_idx].frames[way].dirty <= 1'b0;
                end
                else begin
                    // Successful last writeback beat clears dirty. A later store
                    // or final refill update on this edge takes precedence.
                    if (writeback_complete && wb_set == INDEX_W'(set_idx) && wb_way == WAY_W'(way)) begin
                        cache[set_idx].frames[way].dirty <= 1'b0;
                    end

                    // A failed write-back drops the line. Memory keeps whichever
                    // beats it accepted; the next access to the line refills it.
                    if (failed_writeback && wb_set == INDEX_W'(set_idx) && wb_way == WAY_W'(way)) begin
                        cache[set_idx].frames[way].valid <= 1'b0;
                        cache[set_idx].frames[way].dirty <= 1'b0;
                    end

                    if (failed_fill && miss_addr.idx == INDEX_W'(set_idx) && victim_way == WAY_W'(way)) begin
                        cache[set_idx].frames[way].valid <= 0;
                    end

                    if (selected_store) begin
                        cache[set_idx].frames[way].dirty <= 1'b1;
                    end

                    if (selected_fill && last_beat) begin
                        cache[set_idx].frames[way].tag <= miss_addr.tag;
                        cache[set_idx].frames[way].valid <= 1'b1;
                        cache[set_idx].frames[way].dirty <= miss_write;
                    end
                end
            end

            for (genvar word_idx = 0; word_idx < WORDS; word_idx++) begin : words
                always_ff @(posedge clk or negedge n_rst) begin : data_register
                    if (!n_rst) begin
                        cache[set_idx].frames[way].data[word_idx] <= '0;
                    end
                    else begin
                        if (selected_store && addr.woff == WORD_OFFSET_W'(word_idx)) begin
                            cache[set_idx].frames[way].data[word_idx] <= hit_store_word;
                        end

                        if (selected_fill && int'(beat) == word_idx / 2) begin
                            cache[set_idx].frames[way].data[word_idx] <= fill_words[word_idx % 2];
                        end
                    end
                end
            end
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            state <= DCACHE_IDLE;
            victim_way <= 0;
            flushing <= 0;
            flush_idx <= '0;
            flush_way <= 0;
            maintenance_done <= 0;
        end
        else begin
            state <= next_state;
            victim_way <= next_victim_way;
            flushing <= next_flushing;
            flush_idx <= next_flush_idx;
            flush_way <= next_flush_way;
            maintenance_done <= next_flushed;
        end
    end

    // A failed refill raises cache_error for one cycle; active qualifies it
    // onto the waiting load or store as an access fault above.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            cache_error <= 0;
        end
        else begin
            if (cache_error) begin
                cache_error <= 0;
            end

            if (failed_fill) begin
                cache_error <= 1;
            end
        end
    end

    // A failed write-back belongs to no instruction: the store that dirtied
    // the line retired earlier. Report it to the hart's error record instead.
    // Register the completed beat's line before advancing the outbound request.
    always_ff @(posedge clk or negedge n_rst) begin : writeback_error_report
        if (!n_rst) begin
            dcache.writeback_failed <= 1'b0;
            dcache.writeback_failed_line <= '0;
        end
        else begin
            dcache.writeback_failed <= failed_writeback;
            if (failed_writeback) begin
                dcache.writeback_failed_line <= {memory_request_r.address, 3'b0} & ~word_t'(LINE_BYTES - 1);
            end
        end
    end

    // The hart supplies naturally aligned accesses. Check that obligation in
    // simulation before any access reaches the cache arrays.
    always @(posedge clk) begin
        if (n_rst && active && !maintenance) begin
            assert ((dcache.size != ACCESS_HALF || !dcache.address[0]) &&
                (dcache.size != ACCESS_WORD || dcache.address[1:0] == 0))
            else begin
                $fatal(1, "Misaligned D-cache access at %08x", dcache.address);
            end
        end
    end
endmodule
`endif
