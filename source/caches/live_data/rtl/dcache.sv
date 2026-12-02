`ifndef DCACHE
`define DCACHE

`include "riscv_pkg.vh"
`include "memory_map_pkg.vh"
`include "memory_bus_pkg.vh"
`include "dcache_uarch_pkg.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "dcache_if.vh"

// Blocking write-back/write-allocate D-cache: 2**DIDX_W sets, two ways and 16-byte lines.
// Live tag lookup completes warm accesses in one cycle. clk/n_rst clock and
// asynchronously clear state; clean/halt request dirty-line maintenance.
// Hart and fabric handshakes are defined in dcache_if.vh/cache_fabric_if.vh.
// The coherence sideband drives an idle request and snoop answers for the
// private fabric, and carries the hart's line lock.
module dcache (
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
    import dcache_uarch_pkg::*;
    import core_memory_pkg::*;
    import memory_bus_pkg::*;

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
    assign dcache.snooped_address = snooped_address_r;

    if (DIDX_W < 1 || DIDX_W > 27) begin : invalid_geometry
        $error("D-cache DIDX_W must be 1..27");
    end
    if ((memory_map_pkg::RAM_BASE % 16) != 0) begin : unaligned_base
        $error("%s: ram_base=%0d: must be a multiple of sixteen bytes with this D-cache",
            `PRISM_MEMORY_MAP_SOURCE, memory_map_pkg::RAM_BASE);
    end

    if ((`PRISM_RAM_BYTES % 16) != 0) begin : partial_line
        $error("%s: ram_bytes=%0d: must be a multiple of sixteen bytes with this D-cache",
            `PRISM_MEMORY_MAP_SOURCE, `PRISM_RAM_BYTES);
    end

    dcache_set_t [NUM_SETS-1:0] cache;
    dcache_state_t state;
    dcache_state_t next_state;
    daddr_t addr;
    daddr_t probe_addr; // alias of live address; interface probe_* inputs are unused
    daddr_t miss_addr;
    logic victim_way; // LRU way captured when the miss begins
    logic next_victim_way;
    logic flushing; // redirects writeback completion back to the flush scan
    logic next_flushing;
    logic [DIDX_W-1:0] flush_idx; // scan set, reset when CLEAN resumes
    logic [DIDX_W-1:0] next_flush_idx;
    logic flush_way; // dirty way captured for the current flush writeback
    logic next_flush_way;
    logic next_flushed;
    logic maintenance;
    logic maintenance_done;
    assign maintenance = dcache.halt || dcache.clean;
    assign dcache.flushed = dcache.halt && maintenance_done;
    assign dcache.clean_done = dcache.clean && !dcache.halt && maintenance_done;
    logic [1:0] hit;
    logic [1:0] probe_hit;
    logic active;
    logic hit_way;
    logic beat_high;
    logic is_fill;
    logic is_writeback;
    logic [DIDX_W-1:0] wb_set;
    logic wb_way;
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

    assign capture_flush = state == DCACHE_FLUSH &&
        (cache[flush_idx].frames[0].dirty || cache[flush_idx].frames[1].dirty);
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

    always_comb begin : build_memory_request
        daddr_t refill_address;
        dcache_state_t request_state;
        logic [DIDX_W-1:0] selected_set;
        logic selected_way;
        logic next_beat_high;

        // Prepare the next beat while memory is busy. Completion gates the
        // output registers, rather than selecting their wide address/data mux.
        case (state)
            DCACHE_IDLE: begin
                request_state = cache[addr.idx].frames[cache[addr.idx].lru].dirty
                    ? DCACHE_WB_LOW : DCACHE_FILL_LOW;
            end

            DCACHE_FLUSH: begin
                request_state = DCACHE_WB_LOW;
            end

            // A failed low beat abandons the line's upper beat.
            DCACHE_WB_LOW: begin
                if (failed_writeback) begin
                    request_state = flushing ? DCACHE_FLUSH : DCACHE_FILL_LOW;
                end
                else begin
                    request_state = DCACHE_WB_HIGH;
                end
            end

            DCACHE_WB_HIGH: begin
                request_state = flushing ? DCACHE_FLUSH : DCACHE_FILL_LOW;
            end

            DCACHE_FILL_LOW: begin
                request_state = DCACHE_FILL_HIGH;
            end

            DCACHE_FILL_HIGH: begin
                request_state = DCACHE_IDLE;
            end

            default: begin
                request_state = DCACHE_IDLE;
            end
        endcase
        refill_address = capture_miss ? addr : miss_addr;
        selected_set = capture_miss ? addr.idx : wb_set;
        selected_way = capture_miss ? cache[addr.idx].lru :
            (capture_flush ? next_flush_way : wb_way);
        next_beat_high = request_state == DCACHE_WB_HIGH || request_state == DCACHE_FILL_HIGH;
        memory_request_n = memory_request_r;
        memory_request_n.read = 1'b0;
        memory_request_n.write = 1'b0;
        memory_request_n.mask = '1;

        // Completion captures refill data and launches the next registered
        // beat at the same edge, without response buffers or turnaround states.
        case (request_state)
            DCACHE_FILL_LOW, DCACHE_FILL_HIGH: begin
                memory_request_n.read = 1'b1;
                memory_request_n.address = {
                    refill_address.tag, refill_address.idx, next_beat_high};
            end

            DCACHE_WB_LOW, DCACHE_WB_HIGH: begin
                memory_request_n.write = 1'b1;
                memory_request_n.address = {
                    cache[selected_set].frames[selected_way].tag, selected_set, next_beat_high};
                memory_request_n.write_data = {
                    cache[selected_set].frames[selected_way].data[{next_beat_high, 1'b1}],
                    cache[selected_set].frames[selected_way].data[{next_beat_high, 1'b0}]};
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
    for (genvar way = 0; way < 2; way++) begin : lookup
        assign probe_hit[way] = cache[probe_addr.idx].frames[way].valid &&
            cache[probe_addr.idx].frames[way].tag == probe_addr.tag;
    end

    assign hit_way = hit[1];
    assign selected_word = cache[addr.idx].frames[hit_way].data[addr.woff];
    assign shifted_word = selected_word >> (8 * addr.boff);
    assign is_fill = state == DCACHE_FILL_LOW || state == DCACHE_FILL_HIGH;
    assign is_writeback = state == DCACHE_WB_LOW || state == DCACHE_WB_HIGH;
    assign beat_high = state == DCACHE_FILL_HIGH || state == DCACHE_WB_HIGH;
    assign wb_set = flushing ? flush_idx : miss_addr.idx;
    assign wb_way = flushing ? flush_way : victim_way;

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
    // before FILL_LOW/HIGH installs its replacement. Each wait holds that beat.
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
                    next_victim_way = cache[addr.idx].lru;
                    next_state = cache[addr.idx].frames[cache[addr.idx].lru].dirty
                        ? DCACHE_WB_LOW : DCACHE_FILL_LOW;
                end
            end

            // Low beat completion launches the upper half of the victim. A
            // failed low beat skips it: the line is dropped either way.
            DCACHE_WB_LOW: begin
                if (!cache_bus.data_wait) begin
                    if (cache_bus.data_error) begin
                        next_state = flushing ? DCACHE_FLUSH : DCACHE_FILL_LOW;
                    end
                    else begin
                        next_state = DCACHE_WB_HIGH;
                    end
                end
            end

            // Completion clears dirty in metadata below: a successful upper
            // beat leaves the line clean, a failed one drops it.
            DCACHE_WB_HIGH: begin
                if (!cache_bus.data_wait) begin
                    next_state = flushing ? DCACHE_FLUSH : DCACHE_FILL_LOW;
                end
            end

            // The first half is stored while the line remains uninstalled.
            DCACHE_FILL_LOW: begin
                if (!cache_bus.data_wait) begin
                    next_state = DCACHE_FILL_HIGH;
                end
            end

            // The upper successful beat installs valid/tag/dirty together.
            DCACHE_FILL_HIGH: begin
                if (!cache_bus.data_wait) begin
                    next_state = DCACHE_IDLE;
                end
            end

            // Prefer dirty way 0, then way 1; advance only after both clean.
            DCACHE_FLUSH: begin
                if (cache[flush_idx].frames[0].dirty || cache[flush_idx].frames[1].dirty) begin
                    next_flush_way = !cache[flush_idx].frames[0].dirty;
                    next_state = DCACHE_WB_LOW;
                end
                else if (flush_idx == DIDX_W'(NUM_SETS-1)) begin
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
    // word. The second successful beat installs the whole line with dirty set
    // for that store. The held hart request then completes as a cache hit.
    // Fixed destinations below avoid a variable-index next-cache write mux.
    word_t hit_store_word;
    word_t [1:0] fill_words;
    logic fill_complete;
    logic writeback_complete;
    logic store_hit;
    assign hit_store_word = merge_store(selected_word, dcache.write_data, dcache.size, addr.boff);
    assign fill_complete = is_fill && !cache_bus.data_wait && !cache_bus.data_error;
    assign writeback_complete = is_writeback && !cache_bus.data_wait && !cache_bus.data_error && beat_high;
    assign store_hit = dcache.hit && !uncached && dcache.write_enable;
    for (genvar half = 0; half < 2; half++) begin : format_refill
        assign fill_words[half] = miss_write && miss_addr.woff[1] == beat_high && miss_addr.woff[0] == 1'(half)
        ? merge_store(cache_bus.data_read_data[32*half +: 32],
            miss_write_data, miss_size, miss_addr.boff)
        : cache_bus.data_read_data[32*half +: 32];
    end

    for (genvar set_idx = 0; set_idx < NUM_SETS; set_idx++) begin : cache_sets
        always_ff @(posedge clk or negedge n_rst) begin : replacement_bit
            if (!n_rst) begin
                cache[set_idx].lru <= '0;
            end
            else if (dcache.hit && !uncached && addr.idx == DIDX_W'(set_idx)) begin
                cache[set_idx].lru <= !hit_way;
            end
        end

        for (genvar way = 0; way < 2; way++) begin : ways
            wire selected_fill = fill_complete && miss_addr.idx == DIDX_W'(set_idx) && victim_way == 1'(way);
            wire selected_store = store_hit && addr.idx == DIDX_W'(set_idx) && hit_way == 1'(way);

            always_ff @(posedge clk or negedge n_rst) begin : metadata
                if (!n_rst) begin
                    cache[set_idx].frames[way].tag <= '0;
                    cache[set_idx].frames[way].valid <= 1'b0;
                    cache[set_idx].frames[way].dirty <= 1'b0;
                end
                else begin
                    // Successful upper writeback clears dirty. A later store
                    // or final refill update on this edge takes precedence.
                    if (writeback_complete && wb_set == DIDX_W'(set_idx) && wb_way == 1'(way)) begin
                        cache[set_idx].frames[way].dirty <= 1'b0;
                    end

                    // A failed write-back drops the line. Memory keeps whichever
                    // beats it accepted; the next access to the line refills it.
                    if (failed_writeback && wb_set == DIDX_W'(set_idx) && wb_way == 1'(way)) begin
                        cache[set_idx].frames[way].valid <= 1'b0;
                        cache[set_idx].frames[way].dirty <= 1'b0;
                    end

                    if (failed_fill && miss_addr.idx == DIDX_W'(set_idx) && victim_way == 1'(way)) begin
                        cache[set_idx].frames[way].valid <= 0;
                    end

                    if (selected_store) begin
                        cache[set_idx].frames[way].dirty <= 1'b1;
                    end

                    if (selected_fill && beat_high) begin
                        cache[set_idx].frames[way].tag <= miss_addr.tag;
                        cache[set_idx].frames[way].valid <= 1'b1;
                        cache[set_idx].frames[way].dirty <= miss_write;
                    end
                end
            end

            for (genvar word_idx = 0; word_idx < 4; word_idx++) begin : words
                always_ff @(posedge clk or negedge n_rst) begin : data_register
                    if (!n_rst) begin
                        cache[set_idx].frames[way].data[word_idx] <= '0;
                    end
                    else begin
                        if (selected_store && addr.woff == DBLK_W'(word_idx)) begin
                            cache[set_idx].frames[way].data[word_idx] <= hit_store_word;
                        end

                        if (selected_fill && beat_high == 1'(word_idx / 2)) begin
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
                dcache.writeback_failed_line <= {memory_request_r.address, 3'b0} &
                    ~word_t'((1 << (DBLK_W + DBYT_W)) - 1);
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
