`include "dcache_uarch_pkg.vh"
`include "memory_map_pkg.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "nonblocking_data_if.vh"

// Two outstanding requests share one registered coherent fabric channel,
// timed like gem5's classic cache with one line transfer at a time.
// - A hit completes on its acceptance edge, also while a line transfers.
// - A miss requests its line on the next cycle when the fabric is free, or in
//   the cycle after the transfer ahead of it. One accepted in the last cycle of
//   a transfer starts a cycle later unless a victim already waits. Misses
//   transfer in acceptance order. A second request for a line in transfer
//   waits and then uses the installed line.
// - The victim is chosen when the line arrives. A dirty victim moves to one
//   of WRITE_BUFFERS buffers and returns to memory when no miss wants the
//   fabric, except that a full set of buffers or a miss on a buffered line
//   makes it go first. A clean victim's eviction notice holds a buffer until
//   it is sent, without a transfer. Requests pause while a victim takes the
//   last buffer.
// - A hit and a miss accepted in one cycle, the port's request and the one
//   behind it, proceed together. The second lookup shares the snoop's reads.
//   Two hits take consecutive cycles; with LRU, the lower way of a pair in
//   one set counts as the older.
// In the cycle that installs a line, a request waits if it stores to the way
// being written. One for the arriving line joins the install: a store hits, and
// a load gets its response three cycles later, as gem5 answers a load from a line
// that arrived a cycle earlier; other requests proceed meanwhile. capture_miss
// counts accepted cache misses. See nonblocking_data_if.vh for completion. Rising clk,
// asynchronous active-low reset.
module nonblocking_cache (
    input logic clk,
    input logic n_rst,
    nonblocking_data_if.cache port,
    cache_fabric_if.dcache cache_bus,
    coherent_bus_if.cache coherence,
    output logic capture_miss
);
    import riscv_pkg::*;
    import memory_bus_pkg::*;
    import core_memory_pkg::*;
    import dcache_uarch_pkg::*;
    import coherence_pkg::*;
    import cache_replacement_pkg::*;

    typedef logic [DIDX_W-1:0] index_t;
    typedef word_t [(1 << DBLK_W)-1:0] line_t;
    typedef logic [(WRITE_BUFFERS > 1 ? $clog2(WRITE_BUFFERS) : 1)-1:0] buffer_index_t;
    typedef logic [$clog2(WRITE_BUFFERS+1)-1:0] buffer_count_t;
    localparam line_beat_t LAST = line_beat_t'(LINE_BEATS - 1);
    localparam cache_state_t CLEAN = COHERENCE_PROTOCOL == MESI ? EXCLUSIVE : SHARED;
    localparam dcache_state_t FILL = LINE_BEATS == 1 ? DCACHE_FILL_HIGH : DCACHE_FILL_LOW;
    localparam dcache_state_t WRITEBACK = LINE_BEATS == 1 ? DCACHE_WB_HIGH : DCACHE_WB_LOW;

    typedef struct packed {
        daddr_t addr;
        access_size_t size;
        word_t data;
        logic write;
        logic posted;
        logic id;
    } request_t;

    typedef struct packed {
        logic read;
        logic write;
        coherent_request_t kind;
        cache_beat_address_t address;
        beat_t data;
        byte_mask_t mask;
    } beat_request_t;
    (* DONT_TOUCH = "true" *) beat_request_t memory_request_r;

    function automatic word_t line_base(input word_t address);
        return address & ~word_t'(DLINE_BYTES - 1);
    endfunction

    function automatic byte_mask_t access_mask(input request_t access);
        byte_mask_t mask;
        case (access.size)
            ACCESS_BYTE: begin
                mask = 8'h01;
            end

            ACCESS_HALF: begin
                mask = 8'h03;
            end

            default: begin
                mask = 8'h0f;
            end
        endcase
        return mask << access.addr[2:0];
    endfunction

    function automatic word_t load_data(input word_t data, input request_t access);
        word_t shifted;
        shifted = data >> (8 * access.addr.boff);
        case (access.size)
            ACCESS_BYTE: begin
                return {24'b0, shifted[7:0]};
            end

            ACCESS_HALF: begin
                return {16'b0, shifted[15:0]};
            end

            default: begin
                return shifted;
            end
        endcase
    endfunction

    function automatic line_t merge(input line_t old_line, input request_t access);
        line_t result;
        word_t data;
        byte_mask_t lanes;
        result = old_line;
        data = access.data << (8 * access.addr.boff);
        lanes = access_mask(access) >> (4 * access.addr.woff[0]);
        for (int b = 0; b < 4; b++) begin
            if (lanes[b]) begin
                result[access.addr.woff][8*b +: 8] = data[8*b +: 8];
            end
        end
        return result;
    endfunction

    // An accepted request that did not complete at once.
    typedef struct packed {
        request_t access;
        logic retry; // look up again: uncached, an upgrade or behind a miss on its line
        logic launched; // its fabric transaction has started
    } slot_t;

    // A dirty line on its way to memory, or a notice that a clean line left.
    typedef struct packed {
        logic valid;
        logic notice; // a clean line's eviction: no transfer, and no data to supply
        logic kept; // a clean copy stays in way of the line's set
        way_t way;
        logic [31:LINE_OFFSET_W] line;
        beat_t [LINE_BEATS-1:0] data;
    } victim_t;

    request_t incoming;
    slot_t head; // the older request
    slot_t tail;
    logic occupied; // head is valid
    logic full; // head and tail are valid
    logic merged_fault;
    dcache_state_t state;
    logic filling;
    logic writing_back;
    logic flushing;
    logic fill_waits; // transfer holds head's complete line
    logic installing; // and it enters the cache in this cycle
    logic granted; // head's upgrade completed on the last edge
    logic io_pending;
    logic io_done;
    word_t io_data;
    logic failed;
    logic shared_fill;
    line_beat_t beat;
    index_t scan;
    beat_t [LINE_BEATS-1:0] transfer; // the line being filled
    victim_t [WRITE_BUFFERS-1:0] victims; // oldest first, without gaps
    buffer_index_t outgoing; // the buffer that state WB transfers
    logic maintenance;
    logic locked;
    logic lock_granted;
    logic lock_done;
    logic release_lock;

    // Tags remain visible to peer lookups until installation. Only the
    // coherence state needs reset; it masks unwritten tags and lines. The
    // memories read without a clock, so a hit completes on its acceptance edge.
    // Each read port serves one set in every way.
    localparam int LOOKUP = 0; // set_index: the port's request or head's second lookup
    localparam int PROBE = 1; // probe_addr: the snoop or the request behind the port
    localparam int EVICT = 2; // evict_set: the line that leaves
    localparam int READS = 3;
    cache_state_t states [NUM_SETS][DWAYS];
    index_t [READS-1:0] read_set;
    logic [DWAYS-1:0][READS-1:0][DTAG_W-1:0] way_tag;
    line_t [DWAYS-1:0][READS-1:0] way_line;
    snoop_command_t command;
    daddr_t snoop_addr;
    logic snooping;
    logic answered;
    logic lookup;
    logic snoop_hit; // probe_hit, meaningful while a snoop command is present
    way_t snoop_way;
    logic snoop_failure;
    logic [WRITE_BUFFERS-1:0] snoop_victim; // the buffer that holds the snooped line
    logic abort_request;
    logic snoop_busy;

    assign filling = state == DCACHE_FILL_LOW || state == DCACHE_FILL_HIGH;
    assign writing_back = state == DCACHE_WB_LOW || state == DCACHE_WB_HIGH;
    assign maintenance = port.clean || port.halt;
    assign snooping = command == SNOOP_READ || command == SNOOP_INVALIDATE;
    assign lookup = snooping && !answered;
    assign snoop_failure = command == SNOOP_WRITE_FAILED;
    assign snoop_busy = snooping || snoop_failure;
    assign port.snooped = snooping;
    assign port.snooped_address = snoop_addr;

    // One lookup serves the snoop or, without one, the request behind the port.
    request_t behind;
    daddr_t probe_addr;
    logic probe_hit;
    way_t probe_way;
    line_t probe_line;

    assign behind = '{addr: daddr_t'(port.behind_address), size: port.behind_size, data: port.behind_write_data,
        write: port.behind_write, posted: 1'b0, id: port.id};
    assign probe_addr = snoop_busy ? snoop_addr : behind.addr;
    assign probe_line = way_line[probe_way][PROBE];
    assign snoop_hit = probe_hit;
    assign snoop_way = probe_way;

    always_comb begin
        probe_way = '0;
        probe_hit = 1'b0;
        for (int way = 0; way < DWAYS; way++) begin
            if (states[probe_addr.idx][way] != INVALID && way_tag[way][PROBE] == probe_addr.tag) begin
                probe_way = way_t'(way);
                probe_hit = 1'b1;
            end
        end
    end

    for (genvar entry = 0; entry < WRITE_BUFFERS; entry++) begin : snooped_victims
        assign snoop_victim[entry] = victims[entry].valid && !victims[entry].notice &&
            victims[entry].line == snoop_addr[31:LINE_OFFSET_W];
    end

    // Another requester can win before the first beat. The peer's fabric takes
    // a buffered line over, and an upgrade needs a fresh lookup. An upgrade
    // whose line failed to reach memory ends too: granted later, it would
    // discard the copy a peer has modified since.
    assign abort_request = (lookup && writing_back && snoop_victim != '0) ||
        ((lookup || snoop_failure) && state == DCACHE_UPGRADE && snoop_hit &&
        snoop_addr[31:LINE_OFFSET_W] == head.access.addr[31:LINE_OFFSET_W]);

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            command <= SNOOP_NONE;
            snoop_addr <= '0;
            answered <= 1'b0;
            coherence.snoop_response <= SNOOP_PENDING;
            coherence.snoop_line <= '0;
        end
        else begin
            command <= coherence.snoop_command;
            snoop_addr <= daddr_t'(coherence.snoop_address);
            answered <= snooping;
            if (!snooping || coherence.snoop_command == SNOOP_NONE) begin
                coherence.snoop_response <= SNOOP_PENDING;
            end
            else if (lookup) begin
                coherence.snoop_line <= probe_line;
                if (snoop_hit && states[snoop_addr.idx][snoop_way] == MODIFIED) begin
                    coherence.snoop_response <= SNOOP_DIRTY;
                end
                else if (snoop_hit) begin
                    coherence.snoop_response <= SNOOP_CLEAN;
                end
                else begin
                    coherence.snoop_response <= SNOOP_MISS;
                end

                for (int entry = 0; entry < WRITE_BUFFERS; entry++) begin
                    if (snoop_victim[entry]) begin
                        coherence.snoop_line <= victims[entry].data;
                        coherence.snoop_response <= SNOOP_DIRTY;
                    end
                end
            end
        end
    end

    request_t access; // the request looked up this cycle
    index_t set_index;
    logic [DWAYS-1:0] valid_ways;
    way_t replacement_way;
    way_t matched_way;
    logic resident;
    logic follows_head; // the port's request is for the line of the older request
    logic behind_follows_head;
    logic usable;
    logic cached;
    logic absent_store;
    logic running;
    logic service; // head looks up again
    logic accepted;
    logic immediate;
    logic enqueue;
    logic finish; // head completes
    logic local_hit;
    logic behind_resident;
    logic behind_usable;
    logic behind_waits; // it cannot be taken in this cycle
    request_t missing; // the accepted request that misses
    logic missing_resident;
    logic missing_evicted; // it hit the line that leaves in this cycle
    request_t touching; // the request that hits
    way_t touching_way;
    slot_t arrival; // missing as it enters a slot
    logic arrival_merges; // an older request is for the same line
    logic arrival_evicted; // it hit the line that leaves in this cycle
    logic install_conflict;
    logic open; // the port takes a request that has no conflict with the install
    logic joins; // the accepted request is for the arriving line
    logic joined; // the response of such a load is due
    logic joined_id;
    word_t joined_data;
    logic [1:0] joined_wait; // cycles until that response
    logic joined_done; // before a refill reports a younger request
    logic pause_held; // an access met the pause on the last edge
    logic filled_late; // the line to install came on a late transfer
    logic buffer_pause;

    // The line that leaves the cache: head's victim, or a dirty way of the
    // scanned set.
    index_t evict_set;
    way_t evict_way;
    way_t dirty_way;
    logic scan_dirty;
    logic evict; // it is dirty and enters the write buffers
    logic clean_evict; // it is clean and its notice enters the write buffers
    victim_t evicted;

    assign incoming = '{addr: daddr_t'(port.address), size: port.size, data: port.write_data,
        write: port.write, posted: port.posted, id: port.id};
    assign service = occupied && head.retry && !head.launched && !snoop_busy && !failed;
    assign access = service ? head.access : incoming;
    assign set_index = access.addr.idx;
    assign cached = memory_map_pkg::is_cacheable(access.addr);
    assign absent_store = cached && access.write && !memory_map_pkg::is_reservable(access.addr);

    // No access is accepted in the cycle in which a line may take the last
    // buffer. gem5 refuses one until its next write-back leaves, and an access
    // it refused returns a cycle later, or at once when the line came on a late
    // transfer, whose write-back leaves before the next edge.
    assign buffer_pause = pause_held ||
        (installing && (WRITE_BUFFERS == 1 || victims[WRITE_BUFFERS > 1 ? WRITE_BUFFERS - 2 : 0].valid));

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            running <= 1'b0;
            joined <= 1'b0;
            joined_id <= 1'b0;
            joined_data <= '0;
            joined_wait <= '0;
        end
        else begin
            running <= 1'b1;
            if (joins && !port.write) begin
                joined <= 1'b1;
                joined_id <= port.id;
                joined_data <= load_data(installed[incoming.addr.woff], incoming);
                joined_wait <= 2'd2;
            end
            else begin
                joined_wait <= joined_wait == '0 ? '0 : joined_wait - 1'b1;
                joined <= joined && !joined_done;
            end
        end
    end

    always_comb begin
        resident = 1'b0;
        matched_way = '0;
        for (int way = 0; way < DWAYS; way++) begin
            if (states[set_index][way] != INVALID && way_tag[way][LOOKUP] == access.addr.tag) begin
                matched_way = way_t'(way);
                resident = 1'b1;
            end
        end
    end

    always_comb begin
        dirty_way = '0;
        scan_dirty = 1'b0;
        for (int way = 0; way < DWAYS; way++) begin
            valid_ways[way] = states[evict_set][way] != INVALID;
            if (states[scan][way] == MODIFIED) begin
                dirty_way = way_t'(way);
                scan_dirty = 1'b1;
            end
        end
    end

    assign evict_set = state == DCACHE_FLUSH ? scan : head.access.addr.idx;
    assign evict_way = state == DCACHE_FLUSH ? dirty_way : replacement_way;
    assign evict = states[evict_set][evict_way] == MODIFIED &&
        (installing || (state == DCACHE_FLUSH && !snoop_busy));
    assign clean_evict = installing && states[evict_set][evict_way] != MODIFIED &&
        states[evict_set][evict_way] != INVALID;
    assign evicted = '{
        valid: 1'b1,
        notice: !evict,
        kept: state == DCACHE_FLUSH,
        way: evict_way,
        line: {way_tag[evict_way][EVICT], evict_set},
        data: way_line[evict_way][EVICT]
    };

    // The installed line replaces its victim for every lookup from the next
    // cycle on, so a hit on the victim in this cycle is a miss.
    assign arrival_evicted = installing && resident && set_index == evict_set && matched_way == evict_way;
    // A store that waits for ownership leaves its line resident with the older
    // data, so a request for head's line waits behind head instead of hitting.
    assign follows_head = occupied && !service &&
        incoming.addr[31:LINE_OFFSET_W] == head.access.addr[31:LINE_OFFSET_W];
    assign behind_follows_head = occupied &&
        behind.addr[31:LINE_OFFSET_W] == head.access.addr[31:LINE_OFFSET_W];
    assign usable = resident && !arrival_evicted && !follows_head &&
        (!access.write || states[set_index][matched_way] != SHARED || (service && granted));
    assign install_conflict = installing && (incoming.addr[31:LINE_OFFSET_W] == head.access.addr[31:LINE_OFFSET_W] ||
        (port.write && resident && matched_way == evict_way && set_index != evict_set));
    assign open = running && !snoop_busy && !maintenance && !service && !full && !buffer_pause && (!occupied || (cached && !port.lock && (!head.retry || head.launched) && !io_pending &&
        !io_done && (port.posted || head.access.posted || port.id != head.access.id))) &&
        (port.posted || !joined || port.id != joined_id) && (!port.lock || !port.lock_wait);
    // A store to a line that arrives SHARED needs ownership first.
    assign joins = port.valid && open && installing && !port.lock && !absent_store &&
        incoming.addr[31:LINE_OFFSET_W] == head.access.addr[31:LINE_OFFSET_W] &&
        (!port.write || head.access.write || (CLEAN == EXCLUSIVE && !shared_fill));
    // A refill that ends early finishes its request on the next edge.
    assign joined_done = joined && (joined_wait == '0 || fill_error || fill_done);
    assign port.ready = open && (!install_conflict || joins);
    assign accepted = port.valid && port.ready;
    assign immediate = accepted && cached && (usable || absent_store);

    // The request behind the port joins when its outcome differs. One for the
    // port's line waits: a store that needs ownership comes first.
    assign behind_resident = probe_hit &&
        !(installing && behind.addr.idx == evict_set && probe_way == evict_way);
    assign behind_usable = behind_resident && !behind_follows_head &&
        (!behind.write || states[behind.addr.idx][probe_way] != SHARED);
    assign behind_waits = !port.behind || !cached || port.lock || port.posted ||
        behind.addr[31:LINE_OFFSET_W] == incoming.addr[31:LINE_OFFSET_W] ||
        (installing && (behind.addr[31:LINE_OFFSET_W] == head.access.addr[31:LINE_OFFSET_W] ||
        (behind.write && probe_hit && probe_way == evict_way && behind.addr.idx != evict_set)));
    assign port.behind_hit = accepted && !immediate && !(joins && port.write) && behind_usable && !behind_waits;
    assign port.behind_queued = immediate && !absent_store && !behind_usable && !behind_waits;
    assign port.behind_data = load_data(probe_line[behind.addr.woff], behind);

    assign enqueue = (accepted && !immediate && !joins) || port.behind_queued;
    assign missing = port.behind_queued ? behind : incoming;
    assign missing_resident = port.behind_queued ? behind_resident : resident && !arrival_evicted;
    assign missing_evicted = port.behind_queued ? probe_hit && !behind_resident : arrival_evicted;
    assign capture_miss = enqueue && memory_map_pkg::is_cacheable(missing.addr) && !missing_resident;
    assign arrival_merges = occupied && !failed &&
        missing.addr[31:LINE_OFFSET_W] == head.access.addr[31:LINE_OFFSET_W];
    assign arrival = '{
        access: missing,
        retry: !memory_map_pkg::is_cacheable(missing.addr) || arrival_merges || missing_resident,
        launched: 1'b0
    };

    // A fill, upgrade or IO result crosses a register before reaching the core.
    assign local_hit = (immediate && !absent_store) || (service && cached && usable) || port.behind_hit;
    assign touching = port.behind_hit ? behind : access;
    assign touching_way = port.behind_hit ? probe_way : matched_way;
    assign finish = installing || failed || io_done || (service && cached && usable);
    assign port.hit = (immediate || (joins && port.write)) && !port.posted;
    assign port.hit_fault = absent_store;
    assign port.hit_data = load_data(way_line[matched_way][LOOKUP][access.addr.woff], access);
    assign port.response = (finish && !head.access.posted) || joined_done;
    assign port.response_id = joined_done ? joined_id : head.access.id;
    assign port.response_fault = failed;

    line_t installed; // the arriving line with head's store merged
    line_t written; // and with that of a request that joins
    word_t response_word;

    assign installed = head.access.write ? merge(line_t'(transfer), head.access) : line_t'(transfer);
    assign written = joins && incoming.write ? merge(installed, incoming) : installed;

    always_comb begin
        response_word = way_line[matched_way][LOOKUP][head.access.addr.woff];
        if (installing) begin
            response_word = line_t'(transfer) >> (32 * head.access.addr.woff);
        end
        else if (io_done) begin
            response_word = io_data;
        end
    end
    assign port.response_data = joined_done ? joined_data : load_data(response_word, head.access);

    // Locks follow all earlier stores into the cache. The bus sees a low
    // cycle between locks even when the hart immediately starts another.
    assign release_lock = !port.lock || lock_done;
    assign coherence.lock = locked;
    assign port.lock_wait = !lock_granted || lock_done;
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            locked <= 1'b0;
            lock_granted <= 1'b0;
            lock_done <= 1'b0;
            coherence.lock_address <= '0;
        end
        else begin
            lock_granted <= locked && !release_lock && !coherence.lock_wait;
            lock_done <= locked && port.lock &&
                ((accepted && immediate && incoming.write) || (finish && head.access.write));
            if (locked) begin
                if (release_lock) begin
                    locked <= 1'b0;
                end
            end
            else if (port.lock && !occupied && state == DCACHE_IDLE) begin
                locked <= 1'b1;
                coherence.lock_address <= port.address;
            end
        end
    end

    // Replacement takes one update per cycle. A hit in the cycle that installs
    // a line updates it afterwards, as the younger event. gem5 stamps both
    // accesses of a pair with one tick, and its LRU evicts the lower way of a
    // tie. So when the access behind a port hit will hit a lower way of the
    // same set, that way is touched first and the port's way on the next
    // edge, in place of the paired access's own touch.
    logic touch_waits;
    index_t touch_set;
    way_t touch_way;
    logic pair_lower; // the access behind this port hit will hit a lower way of its set
    logic touched_early; // the access behind the port was touched on the last edge
    index_t early_set;
    way_t early_way;
    logic early_match; // this hit is the access touched on the last edge
    update_t update_kind;
    index_t update_set;
    way_t update_way;

    assign pair_lower = POLICY == LRU && immediate && !absent_store && behind_usable && !behind_waits &&
        !snoop_busy && !installing && !touch_waits && behind.addr.idx == set_index && probe_way < matched_way;
    assign early_match = touched_early && local_hit && touching.addr.idx == early_set && touching_way == early_way;

    always_comb begin
        update_kind = IDLE;
        update_set = touching.addr.idx;
        update_way = pair_lower ? probe_way : touching_way;
        if (installing) begin
            update_kind = INSERT;
            update_set = evict_set;
            update_way = evict_way;
        end
        else if (touch_waits) begin
            update_kind = TOUCH;
            update_set = touch_set;
            update_way = touch_way;
        end
        else if (local_hit) begin
            update_kind = TOUCH;
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            touch_waits <= 1'b0;
            touch_set <= '0;
            touch_way <= '0;
            touched_early <= 1'b0;
            early_set <= '0;
            early_way <= '0;
        end
        else begin
            touch_waits <= pair_lower || (local_hit && !early_match && (installing || touch_waits));
            touch_set <= touching.addr.idx;
            touch_way <= touching_way;
            touched_early <= pair_lower;
            early_set <= set_index;
            early_way <= probe_way;
        end
    end

    cache_replacement #(
        .INDEX_W(DIDX_W),
        .WAYS(DWAYS),
        .PORTS(1),
        .POLICY(POLICY),
        .LEVELS(PLRU_LEVELS),
        .SEED(RANDOM_SEED)
    ) replacement (
        .clk(clk),
        .n_rst(n_rst),
        .lookup_set(evict_set),
        .valid_ways(valid_ways),
        .victim_way(replacement_way),
        .update_kind(update_kind),
        .update_set(update_set),
        .update_way(update_way)
    );

    logic wb_error;
    logic wb_done;
    logic fill_error;
    logic fill_done; // the last beat of a successful fill
    logic tail_fills; // the line in transfer is tail's, not head's
    logic lost_store;

    assign wb_error = writing_back && !cache_bus.data_wait && cache_bus.data_error;
    assign wb_done = wb_error || (state == DCACHE_WB_HIGH && !cache_bus.data_wait);
    assign fill_error = filling && !cache_bus.data_wait && cache_bus.data_error;
    assign fill_done = state == DCACHE_FILL_HIGH && !cache_bus.data_wait && !cache_bus.data_error;
    // tail's refill can start, and fail on its first beat, while head's line installs.
    assign tail_fills = full && tail.launched;
    assign lost_store = fill_error && (tail_fills ? tail.access.posted : (head.access.posted ||
        (full && tail.access.posted && tail.access.addr[31:LINE_OFFSET_W] == head.access.addr[31:LINE_OFFSET_W]) ||
        (enqueue && missing.posted && arrival_merges)));

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            port.writeback_failed <= 1'b0;
            port.writeback_failed_line <= '0;
        end
        else begin
            port.writeback_failed <= wb_error || lost_store || snoop_failure;
            if (snoop_failure) begin
                port.writeback_failed_line <= line_base(snoop_addr);
            end
            else if (wb_error || lost_store) begin
                port.writeback_failed_line <= line_base(cache_bus.data_address);
            end
        end
    end

    // Write buffers, shared in order by dirty victims and clean eviction
    // notices as in gem5's write queue. Entries leave when their transfer ends,
    // a snoop takes the line or, for a notice, when it is sent, and a new entry
    // follows the ones that stay. A launch reads this list, so a victim can
    // start its transfer on the edge it arrives.
    victim_t [WRITE_BUFFERS-1:0] victims_next;
    buffer_count_t victims_left;
    logic dirty_waits; // a dirty victim stays or arrives on this edge
    logic notice_sent;
    buffer_index_t notice_entry;
    logic pair_sent; // the entry behind it leaves too

    always_comb begin : next_victims
        victims_next = '0;
        victims_left = '0;
        for (int entry = 0; entry < WRITE_BUFFERS; entry++) begin
            if (victims[entry].valid && !(wb_done && outgoing == buffer_index_t'(entry)) &&
                    !(lookup && snoop_victim[entry]) && !(notice_sent && notice_entry == buffer_index_t'(entry)) &&
                    !(pair_sent && entry == int'(notice_entry) + 1)) begin
                victims_next[buffer_index_t'(victims_left)] = victims[entry];
                victims_left = victims_left + 1'b1;
            end
        end

        if (evict || clean_evict) begin
            victims_next[buffer_index_t'(victims_left)] = evicted;
            victims_left = victims_left + 1'b1;
        end
    end

    always_comb begin
        dirty_waits = evict;
        for (int entry = 0; entry < WRITE_BUFFERS; entry++) begin
            if (victims[entry].valid && !victims[entry].notice && !(wb_done && outgoing == buffer_index_t'(entry)) &&
                    !(lookup && snoop_victim[entry])) begin
                dirty_waits = 1'b1;
            end
        end
    end

    // Fabric arbitration on every edge that leaves the channel free. A miss
    // needs a free buffer for the victim it will find.
    logic fabric_free;
    logic head_waits; // a known miss that has not started
    logic tail_waits;
    logic arrival_left; // a miss accepted in this cycle that no older one precedes
    logic arrival_waits;
    logic wanted; // a miss wants the fabric
    request_t wanted_access;
    logic conflict; // its line is in a write buffer
    buffer_index_t conflict_entry;
    logic notice_conflict; // its line has a notice waiting
    logic notice_needed; // that notice is sent
    buffer_index_t notice_conflict_entry;
    logic buffers_full;
    logic fill_victim; // the arriving line displaces a valid one
    buffer_index_t launch_entry;
    logic buffer_free;
    logic launch_wb;
    logic launch_fill;
    logic launch_direct; // head's uncached access or upgrade
    logic channel_late; // gem5 sent the transfer on the channel after its cycle's edge
    logic notice_took_channel; // a notice held back a launch on the last edge
    logic wanted_before; // a miss was left waiting for the fabric on the last edge
    logic starting; // the first cycle of a write-back
    logic refused; // gem5's memory turned a request away earlier in this transfer
    logic dirty_first; // a dirty victim is the oldest entry to send
    logic victim_refused; // it asked for the channel during this transfer, before any miss left waiting
    logic victim_refused_r;
    logic transfer_ends;
    logic notice_ahead; // a notice takes the edge an on-time transfer ends on
    logic late_end; // a late transfer ends on this edge, and no notice is sent
    logic newcomer; // the miss became ready on the edge a late transfer ends, behind a waiting victim

    assign fabric_free = !snoop_busy && ((state == DCACHE_IDLE && !io_pending) || fill_done || fill_error ||
        (wb_done && !flushing) || state == DCACHE_FLUSH);
    assign head_waits = occupied && !head.retry && !head.launched;
    assign tail_waits = full && head.launched && !tail.retry && !tail.launched;
    // A miss accepted on the edge a transfer ends is in time for it when a dirty
    // victim already waits for the channel, or behind a late transfer.
    assign arrival_left = enqueue && !arrival.retry && (!occupied || head.launched);
    assign arrival_waits = (state == DCACHE_IDLE || dirty_waits || channel_late) && arrival_left && !missing_evicted;
    assign wanted = head_waits || tail_waits || arrival_waits;

    always_comb begin
        wanted_access = missing;
        if (head_waits) begin
            wanted_access = head.access;
        end
        else if (tail_waits) begin
            wanted_access = tail.access;
        end
    end

    // A miss on a line with a waiting notice sends the notice first, in the
    // same cycle unless the channel is busy and has refused a dirty victim:
    // gem5's queue then sends nothing until the transfer ends. Full buffers send
    // their oldest entry instead, whatever line the miss needs. The oldest
    // entry, not counting a victim already on the channel, is sent when it is a
    // notice and no miss accepted on an earlier edge waits, or when the buffers
    // are full and the channel is free. gem5 frees a victim's buffer as it sends
    // the line, and finds a new miss ready only after its lookup.
    logic [WRITE_BUFFERS > 1 ? $clog2(WRITE_BUFFERS) : 1:0] oldest_waiting;
    victim_t oldest_entry;
    victim_t second_entry;

    assign oldest_waiting = writing_back && outgoing == '0 ? 1 : 0;
    assign oldest_entry = oldest_waiting < WRITE_BUFFERS ? victims[oldest_waiting] : '0;
    assign second_entry = int'(oldest_waiting) + 1 < WRITE_BUFFERS ? victims[int'(oldest_waiting) + 1] : '0;
    always_comb begin
        notice_conflict = 1'b0;
        notice_conflict_entry = '0;
        for (int entry = 0; entry < WRITE_BUFFERS; entry++) begin
            if (victims[entry].valid && victims[entry].notice &&
                    victims[entry].line == wanted_access.addr[31:LINE_OFFSET_W]) begin
                notice_conflict = 1'b1;
                notice_conflict_entry = buffer_index_t'(entry);
            end
        end
    end

    // A dirty victim asks for the channel once the older notices have left. In
    // the first cycle of an on-time write-back its data holds gem5's crossbar,
    // so memory refuses no request before the next cycle.
    assign dirty_first = oldest_entry.valid && !oldest_entry.notice;
    assign victim_refused = victim_refused_r ||
        (!(starting && !channel_late) && dirty_first && (!wanted_before || buffers_full));

    // gem5 counts a fill's victim from the cycle its line arrives, and drops
    // a victim's buffer as it sends the line.
    assign fill_victim = fill_done && states[head.access.addr.idx][replacement_way] != INVALID;
    assign buffers_full = (victims[WRITE_BUFFERS-1].valid && !writing_back) ||
        (fill_victim && (WRITE_BUFFERS == 1 || victims[WRITE_BUFFERS > 1 ? WRITE_BUFFERS - 2 : 0].valid));
    assign newcomer = channel_late && (fill_done || wb_done) && !wanted_before && dirty_first;
    assign notice_needed = wanted && !newcomer && notice_conflict && (fabric_free ? !buffers_full : !victim_refused);
    assign notice_sent = notice_needed || (oldest_entry.valid && oldest_entry.notice &&
        (!(head_waits || tail_waits) || (buffers_full && fabric_free)));
    // gem5's crossbar takes one notice on the clock edge and one after it. A miss
    // that becomes ready on that edge goes ahead of the second.
    assign pair_sent = notice_sent && !notice_needed && second_entry.valid && second_entry.notice &&
        !(head_waits || tail_waits || arrival_left);
    assign notice_entry = notice_needed ? notice_conflict_entry : buffer_index_t'(oldest_waiting);

    always_comb begin
        conflict = 1'b0;
        conflict_entry = '0;
        for (int entry = 0; entry < WRITE_BUFFERS; entry++) begin
            if (victims_next[entry].valid && !victims_next[entry].notice &&
                    victims_next[entry].line == wanted_access.addr[31:LINE_OFFSET_W]) begin
                conflict = 1'b1;
                conflict_entry = buffer_index_t'(entry);
            end
        end
    end

    assign buffer_free = victims_left + buffer_count_t'(fill_done) < buffer_count_t'(WRITE_BUFFERS);
    assign launch_direct = service && fabric_free && state == DCACHE_IDLE && (!cached || (resident && !usable));
    // gem5 sends one packet per tick, so a transfer that follows a notice on
    // the edge a transfer ends leaves after the edge, and memory frees after
    // the edge when it ends. Each such transfer here starts a cycle later
    // instead. A miss on an idle channel starts a cycle ahead of gem5's send,
    // so a notice beside it already precedes it. At the end of a late
    // transfer only requests that waited on the last edge compete, so a
    // waiting dirty victim goes before a miss that became ready on this edge,
    // the oldest one also when that miss needs a line further back.
    // A notice sent there keeps gem5's crossbar busy only up to the next edge,
    // where every request competes and the transfer is on time. A request that
    // memory first refuses in the late transfer's last cycle does the same.
    assign transfer_ends = fill_done || fill_error || wb_done;
    assign late_end = channel_late && !notice_sent && (fill_done || wb_done);
    assign notice_ahead = notice_sent && transfer_ends && !(channel_late && (fill_done || wb_done));
    assign launch_fill = fabric_free && !notice_ahead && wanted && !conflict && buffer_free && !newcomer;
    assign launch_wb = fabric_free && !notice_ahead && !launch_direct && !launch_fill && victims_left != '0 &&
        !victims_next[launch_entry].notice;
    // A notice sent on this edge leaves the buffers with room for one more.
    assign launch_entry = wanted && conflict && !newcomer && (!buffers_full || notice_sent) ? conflict_entry : '0;

    // Slots. finish removes head; a launch marks the slot it serves.
    slot_t head_marked;
    slot_t tail_marked;
    slot_t arrival_marked;

    always_comb begin : mark_slots
        head_marked = head;
        tail_marked = tail;
        arrival_marked = arrival;
        if (launch_direct || (launch_fill && head_waits)) begin
            head_marked.launched = 1'b1;
        end
        else if (state == DCACHE_UPGRADE && (abort_request || !coherence.upgrade_wait)) begin
            head_marked.launched = 1'b0;
        end
        else if (service && cached && !resident) begin
            head_marked.retry = 1'b0;
        end
        tail_marked.launched = tail.launched || (launch_fill && !head_waits && tail_waits);
        arrival_marked.launched = launch_fill && !head_waits && !tail_waits;
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            occupied <= 1'b0;
            full <= 1'b0;
            head <= '0;
            tail <= '0;
        end
        else if (finish) begin
            occupied <= full || enqueue;
            full <= 1'b0;
            head <= full ? tail_marked : arrival_marked;
        end
        else begin
            head <= occupied ? head_marked : arrival_marked;
            tail <= full ? tail_marked : arrival_marked;
            occupied <= occupied || enqueue;
            full <= full || (occupied && enqueue);
        end
    end

    // A failed refill faults a second request for its line without a retry.
    assign merged_fault = failed && full &&
        tail.access.addr[31:LINE_OFFSET_W] == head.access.addr[31:LINE_OFFSET_W];

    assign read_set[LOOKUP] = set_index;
    assign read_set[PROBE] = probe_addr.idx;
    assign read_set[EVICT] = evict_set;

    // transfer keeps a partial fill invisible, even after an error. A clean
    // copy that its write-back loses becomes invalid.
    for (genvar way = 0; way < DWAYS; way++) begin : ways
        logic installs;
        logic stores;
        line_t stored; // the line that hits, with its store merged

        assign installs = installing && evict_way == way_t'(way);
        assign stores = local_hit && touching.write && touching_way == way_t'(way);

        // A hit behind the port has the probe port, because no snoop is present.
        assign stored = merge(port.behind_hit ? way_line[way][PROBE] : way_line[way][LOOKUP], touching);

        lut_ram #(
            .WIDTH(DTAG_W),
            .ADDRESS_WIDTH(DIDX_W),
            .READ_PORTS(READS)
        ) tags (
            .clk(clk),
            .write_enable(installs),
            .write_address(evict_set),
            .write_data(head.access.addr.tag),
            .read_address(read_set),
            .read_data(way_tag[way])
        );

        lut_ram #(
            .WIDTH($bits(line_t)),
            .ADDRESS_WIDTH(DIDX_W),
            .READ_PORTS(READS)
        ) lines (
            .clk(clk),
            .write_enable(installs || stores),
            .write_address(installs ? evict_set : touching.addr.idx),
            .write_data(installs ? written : stored),
            .read_address(read_set),
            .read_data(way_line[way])
        );

        for (genvar idx = 0; idx < NUM_SETS; idx++) begin : sets
            always_ff @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    states[idx][way] <= INVALID;
                end
                else if ((lookup || snoop_failure) && snoop_hit &&
                    snoop_addr.idx == index_t'(idx) && snoop_way == way_t'(way)) begin
                    states[idx][way] <= command == SNOOP_READ ? SHARED : INVALID;
                end
                else if (installs && evict_set == index_t'(idx)) begin
                    if (head.access.write || (joins && incoming.write)) begin
                        states[idx][way] <= MODIFIED;
                    end
                    else begin
                        states[idx][way] <= shared_fill ? SHARED : CLEAN;
                    end
                end
                else if (stores && touching.addr.idx == index_t'(idx)) begin
                    states[idx][way] <= MODIFIED;
                end
                else if (evict && evicted.kept && evict_set == index_t'(idx) && evict_way == way_t'(way)) begin
                    states[idx][way] <= CLEAN;
                end
                else if (wb_error && victims[outgoing].kept && index_t'(victims[outgoing].line) == index_t'(idx) &&
                    victims[outgoing].way == way_t'(way)) begin
                    states[idx][way] <= INVALID;
                end
            end
        end
    end

    line_beat_t next_beat;

    assign next_beat = beat + 1'b1;
    assign installing = fill_waits && !snoop_busy;
    assign cache_bus.data_read = memory_request_r.read;
    assign cache_bus.data_write = memory_request_r.write;
    assign cache_bus.data_address = {memory_request_r.address, 3'b0};
    assign cache_bus.data_mask = memory_request_r.mask;
    assign cache_bus.data_write_data = memory_request_r.data;
    assign coherence.request = memory_request_r.kind;
    assign port.flushed = state == DCACHE_CLEAN && port.halt;
    assign port.clean_done = state == DCACHE_CLEAN && port.clean && !port.halt;

    // IDLE leaves the channel free or runs an uncached beat (io_pending). WB
    // and FILL hold a beat through wait, HIGH the last one; their last edge can
    // launch the next transfer. UPGRADE waits for ownership and returns head to
    // its lookup. FLUSH revisits a set until every modified way is clean.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            state <= DCACHE_IDLE;
            memory_request_r <= '0;
            beat <= '0;
            victims <= '0;
            pause_held <= 1'b0;
            filled_late <= 1'b0;
            outgoing <= '0;
            channel_late <= 1'b0;
            notice_took_channel <= 1'b0;
            victim_refused_r <= 1'b0;
            refused <= 1'b0;
            starting <= 1'b0;
            wanted_before <= 1'b0;
            transfer <= '0;
            shared_fill <= 1'b0;
            fill_waits <= 1'b0;
            granted <= 1'b0;
            failed <= 1'b0;
            io_pending <= 1'b0;
            io_done <= 1'b0;
            io_data <= '0;
            flushing <= 1'b0;
            scan <= '0;
        end
        else begin
            victims <= victims_next;
            pause_held <= (evict || clean_evict) && port.valid && !filled_late &&
                victims_left == buffer_count_t'(WRITE_BUFFERS);
            if (fill_done) begin
                filled_late <= channel_late;
            end
            notice_took_channel <= notice_ahead && !pair_sent && (wanted || dirty_waits);
            if (launch_fill) begin
                wanted_before <= head_waits && (full ? !tail.retry : enqueue && !arrival.retry);
            end
            else begin
                wanted_before <= wanted || arrival_left;
            end
            starting <= launch_wb;
            victim_refused_r <= !fabric_free && victim_refused;
            refused <= !fabric_free && (refused || ((wanted_before || dirty_first) && !notice_sent));
            if (launch_fill || launch_wb) begin
                channel_late <= notice_took_channel || (late_end && refused);
            end
            if (notice_sent && notice_entry < outgoing) begin
                outgoing <= pair_sent ? outgoing - buffer_index_t'(2) : outgoing - 1'b1;
            end
            fill_waits <= fill_done || (fill_waits && !installing);
            granted <= state == DCACHE_UPGRADE && !coherence.upgrade_wait && !abort_request;
            io_done <= 1'b0;
            failed <= merged_fault || fill_error;
            if (filling && !cache_bus.data_wait) begin
                transfer[beat] <= cache_bus.data_read_data;
                shared_fill <= coherence.shared;
            end

            if (abort_request) begin
                memory_request_r <= '0;
                state <= flushing ? DCACHE_FLUSH : DCACHE_IDLE;
            end
            else if (launch_fill) begin
                state <= FILL;
                beat <= '0;
                memory_request_r.read <= 1'b1;
                memory_request_r.write <= 1'b0;
                memory_request_r.kind <= wanted_access.write ? COHERENT_READ_EXCLUSIVE : COHERENT_READ;
                memory_request_r.address <= cache_beat_address_t'(line_base(wanted_access.addr) >> 3);
                memory_request_r.mask <= '1;
            end
            else if (launch_wb) begin
                state <= WRITEBACK;
                beat <= '0;
                outgoing <= launch_entry;
                memory_request_r.read <= 1'b0;
                memory_request_r.write <= 1'b1;
                memory_request_r.kind <= COHERENT_WRITEBACK;
                memory_request_r.address <= cache_beat_address_t'({victims_next[launch_entry].line,
                    {LINE_OFFSET_W{1'b0}}} >> 3);
                memory_request_r.mask <= '1;
                memory_request_r.data <= victims_next[launch_entry].data[0];
            end
            else if (launch_direct) begin
                memory_request_r.read <= !cached && !head.access.write;
                memory_request_r.write <= !cached && head.access.write;
                memory_request_r.kind <= cached ? COHERENT_UPGRADE : COHERENT_NONE;
                memory_request_r.address <= head.access.addr[31:3];
                memory_request_r.mask <= access_mask(head.access);
                memory_request_r.data <= beat_t'(head.access.data) << (8 * head.access.addr[2:0]);
                io_pending <= !cached;
                if (cached) begin
                    state <= DCACHE_UPGRADE;
                end
            end
            else begin
                case (state)
                    DCACHE_IDLE: begin
                        if (io_pending && !cache_bus.data_wait) begin
                            memory_request_r <= '0;
                            io_pending <= 1'b0;
                            io_done <= 1'b1;
                            failed <= cache_bus.data_error;
                            io_data <= cache_bus.data_read_data[head.access.addr.woff[0]*32 +: 32];
                        end
                        else if (!occupied && maintenance && victims_left == '0) begin
                            state <= DCACHE_FLUSH;
                            flushing <= 1'b1;
                            scan <= '0;
                        end
                    end

                    DCACHE_UPGRADE: begin
                        if (!coherence.upgrade_wait) begin
                            state <= DCACHE_IDLE;
                            memory_request_r <= '0;
                        end
                    end

                    DCACHE_WB_LOW, DCACHE_WB_HIGH: begin
                        if (wb_done) begin
                            state <= flushing ? DCACHE_FLUSH : DCACHE_IDLE;
                            memory_request_r <= '0;
                        end
                        else if (!cache_bus.data_wait) begin
                            beat <= next_beat;
                            memory_request_r.address <= memory_request_r.address + 1'b1;
                            memory_request_r.data <= victims[outgoing].data[next_beat];
                            if (next_beat == LAST) begin
                                state <= DCACHE_WB_HIGH;
                            end
                        end
                    end

                    DCACHE_FILL_LOW, DCACHE_FILL_HIGH: begin
                        if (fill_done || fill_error) begin
                            state <= DCACHE_IDLE;
                            memory_request_r <= '0;
                        end
                        else if (!cache_bus.data_wait) begin
                            beat <= next_beat;
                            memory_request_r.address <= memory_request_r.address + 1'b1;
                            if (next_beat == LAST) begin
                                state <= DCACHE_FILL_HIGH;
                            end
                        end
                    end

                    DCACHE_FLUSH: begin
                        if (!snoop_busy && !scan_dirty) begin
                            if (&scan) begin
                                state <= DCACHE_CLEAN;
                            end
                            else begin
                                scan <= scan + 1'b1;
                            end
                        end
                    end

                    DCACHE_CLEAN: begin
                        if (!maintenance) begin
                            flushing <= 1'b0;
                            state <= DCACHE_IDLE;
                        end
                    end

                    default: begin
                        state <= DCACHE_IDLE;
                    end
                endcase
            end
        end
    end

`ifndef SYNTHESIS
    dcache_set_t [NUM_SETS-1:0] cache;
    for (genvar idx = 0; idx < NUM_SETS; idx++) begin : inspect
        for (genvar way = 0; way < DWAYS; way++) begin : frames
            assign cache[idx].frames[way] = '{state: states[idx][way], tag: ways[way].tags.storage[idx],
                data: ways[way].lines.storage[idx]};
        end
    end

    always @(posedge clk) begin
        if (n_rst) begin
            assert (!(joined_done && finish))
            else begin
                $fatal(1, "Two responses in one cycle");
            end
        end
        if (n_rst && accepted && port.posted) begin
            assert (port.write && !port.lock && memory_map_pkg::is_reservable(port.address))
            else begin
                $fatal(1, "Posted request must be an unlocked write to installed RAM");
            end
        end
    end
`endif
endmodule
