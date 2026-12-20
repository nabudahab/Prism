`include "dcache_uarch_pkg.vh"
`include "memory_map_pkg.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "nonblocking_data_if.vh"

// Two outstanding requests share one registered coherent fabric channel.
// The oldest miss owns the line transfer. A younger hit can finish during
// refill, except on the incoming line or its victim. A second miss waits
// in the other slot and looks up the installed state before allocating.
// capture_miss counts accepted cache misses. See nonblocking_data_if.vh
// for response timing. Rising clk, asynchronous active-low reset.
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

    request_t incoming;
    request_t head;
    request_t tail;
    logic occupied;
    logic full;
    logic merged_fault;
    dcache_state_t state;
    logic filling;
    logic writing_back;
    logic flushing;
    logic installing;
    logic io_pending;
    logic io_done;
    word_t io_data;
    logic failed;
    logic shared_fill;
    line_beat_t beat;
    index_t scan;
    index_t victim_set;
    way_t victim;
    // Write-back and refill never overlap on the bus, so they share a line buffer.
    beat_t [LINE_BEATS-1:0] transfer;
    logic maintenance;
    logic locked;
    logic lock_granted;
    logic lock_done;
    logic release_lock;

    // Tags remain visible to peer lookups until installation. Only the
    // coherence state needs reset. A full-line write uses one port per way.
    cache_state_t states [NUM_SETS][DWAYS];
    logic [DTAG_W-1:0] tags [NUM_SETS][DWAYS];
    line_t lines [NUM_SETS][DWAYS];
    snoop_command_t command;
    daddr_t snoop_addr;
    logic snooping;
    logic answered;
    logic lookup;
    logic snoop_hit;
    way_t snoop_way;
    logic snoop_failure;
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

    always_comb begin
        snoop_way = '0;
        snoop_hit = 1'b0;
        for (int way = 0; way < DWAYS; way++) begin
            if (states[snoop_addr.idx][way] != INVALID && tags[snoop_addr.idx][way] == snoop_addr.tag) begin
                snoop_way = way_t'(way);
                snoop_hit = 1'b1;
            end
        end
    end

    // Another requester can win before the first beat. Reconsider an
    // interrupted victim or upgrade using the peer's resulting line state.
    assign abort_request = (lookup || snoop_failure) && snoop_hit &&
        (writing_back || state == DCACHE_UPGRADE) &&
        snoop_addr.idx == victim_set && snoop_way == victim;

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
                coherence.snoop_line <= lines[snoop_addr.idx][snoop_way];
                if (!snoop_hit) begin
                    coherence.snoop_response <= SNOOP_MISS;
                end
                else if (states[snoop_addr.idx][snoop_way] == MODIFIED) begin
                    coherence.snoop_response <= SNOOP_DIRTY;
                end
                else begin
                    coherence.snoop_response <= SNOOP_CLEAN;
                end
            end
        end
    end

    request_t access;
    index_t set_index;
    logic [DWAYS-1:0] valid_ways;
    way_t replacement_way;
    way_t matched_way;
    way_t dirty_way;
    logic resident;
    logic dirty;
    logic usable;
    logic cached;
    logic absent_store;
    logic running;
    logic replay;
    logic accepted;
    logic immediate;
    logic enqueue;
    logic finish;
    logic service;
    logic local_hit;
    logic complete;
    logic write_line;
    way_t write_way;
    line_t result_line;
    update_t update_kind;

    assign incoming = '{addr: daddr_t'(port.address), size: port.size, data: port.write_data,
        write: port.write, posted: port.posted, id: port.id};
    assign replay = state == DCACHE_IDLE && occupied;
    assign access = replay ? head : incoming;
    assign set_index = state == DCACHE_FLUSH ? scan : access.addr.idx;
    assign cached = memory_map_pkg::is_cacheable(access.addr);
    assign absent_store = cached && access.write && !memory_map_pkg::is_reservable(access.addr);

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            running <= 1'b0;
        end
        else begin
            running <= 1'b1;
        end
    end

    always_comb begin
        resident = 1'b0;
        dirty = 1'b0;
        matched_way = '0;
        dirty_way = '0;
        for (int way = 0; way < DWAYS; way++) begin
            valid_ways[way] = states[set_index][way] != INVALID;
            if (valid_ways[way] && tags[set_index][way] == access.addr.tag) begin
                matched_way = way_t'(way);
                resident = 1'b1;
            end
            if (states[set_index][way] == MODIFIED) begin
                dirty_way = way_t'(way);
                dirty = 1'b1;
            end
        end
    end

    // An upgrade, same-line access or reference to the outgoing victim
    // waits for a fresh lookup. Other ways of this set remain usable.
    assign usable = resident && (!access.write || states[set_index][matched_way] != SHARED) &&
        !(filling && set_index == victim_set && matched_way == victim);
    assign port.ready = running && !snoop_busy && !maintenance && (!port.lock || !port.lock_wait) &&
        ((state == DCACHE_IDLE && !occupied) ||
         (filling && !full && !port.lock && cached && (port.posted || head.posted || port.id != head.id)));
    assign accepted = port.valid && port.ready;
    assign immediate = accepted && cached && (usable || absent_store);
    assign enqueue = accepted && !immediate;
    assign capture_miss = enqueue && cached && !resident;

    // A fill, upgrade or IO result crosses a register before reaching the core.
    assign service = replay && !snoop_busy && !installing && !failed && !io_done && !io_pending;
    assign local_hit = (immediate && !absent_store) || (service && cached && usable);
    assign finish = installing || failed || io_done || (service && cached && usable);
    assign complete = immediate || finish;
    assign port.response = complete && !access.posted;
    assign port.response_id = access.id;
    assign port.fault = (failed && !head.posted) || (immediate && absent_store);
    assign result_line = installing ? line_t'(transfer) : lines[set_index][matched_way];
    assign port.read_data = load_data(io_done ? io_data : result_line[access.addr.woff], access);

    // A second target for this line uses the installed data, including the
    // first store's bytes. A failed refill faults both targets without retry.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            occupied <= 1'b0;
            full <= 1'b0;
            head <= '0;
            tail <= '0;
        end
        else if (finish) begin
            occupied <= full;
            head <= tail;
            full <= 1'b0;
        end
        else if (enqueue) begin
            if (occupied) begin
                tail <= incoming;
                full <= 1'b1;
            end
            else begin
                head <= incoming;
                occupied <= 1'b1;
            end
        end
    end
    assign merged_fault = failed && full && line_base(head.addr) == line_base(tail.addr);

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
            lock_done <= locked && port.lock && complete && access.write;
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

    assign write_line = installing || (local_hit && access.write);
    assign write_way = installing ? victim : matched_way;
    always_comb begin
        update_kind = IDLE;
        if (installing && !resident) begin
            update_kind = INSERT;
        end
        else if (installing || local_hit) begin
            update_kind = TOUCH;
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
        .lookup_set(set_index),
        .valid_ways(valid_ways),
        .victim_way(replacement_way),
        .update_kind(update_kind),
        .update_set(set_index),
        .update_way(write_way)
    );

    logic wb_error;
    logic wb_done;
    logic fill_error;
    logic lost_store;
    logic launch_wb;
    logic launch_fill;
    logic launch_upgrade;
    way_t target_way;
    word_t target_address;
    beat_t [LINE_BEATS-1:0] target_data;
    line_beat_t next_beat;

    assign wb_error = writing_back && !cache_bus.data_wait && cache_bus.data_error;
    assign wb_done = wb_error || (state == DCACHE_WB_HIGH && !cache_bus.data_wait);
    assign fill_error = filling && !cache_bus.data_wait && cache_bus.data_error;
    assign lost_store = fill_error && (head.posted ||
        (full && tail.posted && line_base(tail.addr) == line_base(head.addr)) ||
        (enqueue && incoming.posted && line_base(incoming.addr) == line_base(head.addr)));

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

    // The line buffer keeps a partial fill invisible, even after an error.
    // A successful write-back leaves a clean copy until replacement.
    for (genvar way = 0; way < DWAYS; way++) begin : ways
        always_ff @(posedge clk) begin
            if (write_line && write_way == way_t'(way)) begin
                tags[set_index][way] <= access.addr.tag;
                lines[set_index][way] <= access.write ? merge(result_line, access) : result_line;
            end
        end
        for (genvar idx = 0; idx < NUM_SETS; idx++) begin : sets
            always_ff @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    states[idx][way] <= INVALID;
                end
                else if ((lookup || snoop_failure) && snoop_hit &&
                    snoop_addr.idx == index_t'(idx) && snoop_way == way_t'(way)) begin
                    states[idx][way] <= command == SNOOP_READ ? SHARED : INVALID;
                end
                else if (wb_done && victim_set == index_t'(idx) && victim == way_t'(way)) begin
                    states[idx][way] <= wb_error ? INVALID : CLEAN;
                end
                else if (write_line && set_index == index_t'(idx) && write_way == way_t'(way)) begin
                    if (access.write) begin
                        states[idx][way] <= MODIFIED;
                    end
                    else begin
                        states[idx][way] <= shared_fill ? SHARED : CLEAN;
                    end
                end
            end
        end
    end

    always_comb begin
        target_way = replacement_way;
        if (state == DCACHE_FLUSH) begin
            target_way = dirty_way;
        end
        else if (resident) begin
            target_way = matched_way;
        end
    end
    assign target_data = lines[set_index][target_way];
    assign target_address = {tags[set_index][target_way], set_index, {LINE_OFFSET_W{1'b0}}};
    assign launch_wb = (state == DCACHE_FLUSH && !snoop_busy && dirty) ||
        (service && cached && !resident && states[set_index][target_way] == MODIFIED);
    assign launch_fill = service && cached && !resident && !launch_wb;
    assign launch_upgrade = service && cached && resident && !usable;
    assign next_beat = beat + 1'b1;

    assign cache_bus.data_read = memory_request_r.read;
    assign cache_bus.data_write = memory_request_r.write;
    assign cache_bus.data_address = {memory_request_r.address, 3'b0};
    assign cache_bus.data_mask = memory_request_r.mask;
    assign cache_bus.data_write_data = memory_request_r.data;
    assign coherence.request = memory_request_r.kind;
    assign port.flushed = state == DCACHE_CLEAN && port.halt;
    assign port.clean_done = state == DCACHE_CLEAN && port.clean && !port.halt;

    // IDLE replays the oldest slot after eviction or snoop withdrawal.
    // WB and FILL hold a beat through wait. HIGH denotes the last beat.
    // FLUSH revisits the same set until every modified way is clean.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            state <= DCACHE_IDLE;
            memory_request_r <= '0;
            beat <= '0;
            victim <= '0;
            victim_set <= '0;
            transfer <= '0;
            shared_fill <= 1'b0;
            installing <= 1'b0;
            failed <= 1'b0;
            io_pending <= 1'b0;
            io_done <= 1'b0;
            io_data <= '0;
            flushing <= 1'b0;
            scan <= '0;
        end
        else begin
            installing <= 1'b0;
            io_done <= 1'b0;
            failed <= merged_fault;
            if (abort_request) begin
                memory_request_r <= '0;
                state <= flushing ? DCACHE_FLUSH : DCACHE_IDLE;
            end
            else if (launch_wb || launch_fill || launch_upgrade) begin
                victim <= target_way;
                victim_set <= set_index;
                transfer <= target_data;
                beat <= '0;
                memory_request_r.mask <= '1;
                memory_request_r.read <= launch_fill;
                memory_request_r.write <= launch_wb;
                memory_request_r.data <= target_data[0];
                if (launch_wb) begin
                    state <= WRITEBACK;
                    memory_request_r.kind <= COHERENT_WRITEBACK;
                    memory_request_r.address <= target_address[31:3];
                end
                else begin
                    memory_request_r.address <= cache_beat_address_t'(line_base(head.addr) >> 3);
                    if (launch_upgrade) begin
                        state <= DCACHE_UPGRADE;
                        memory_request_r.kind <= COHERENT_UPGRADE;
                    end
                    else begin
                        state <= FILL;
                        memory_request_r.kind <= head.write ? COHERENT_READ_EXCLUSIVE : COHERENT_READ;
                    end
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
                            io_data <= cache_bus.data_read_data[head.addr.woff[0]*32 +: 32];
                        end
                        else if (service && !cached) begin
                            io_pending <= 1'b1;
                            memory_request_r.kind <= COHERENT_NONE;
                            memory_request_r.read <= !head.write;
                            memory_request_r.write <= head.write;
                            memory_request_r.address <= head.addr[31:3];
                            memory_request_r.mask <= access_mask(head);
                            memory_request_r.data <= beat_t'(head.data) << (8 * head.addr[2:0]);
                        end
                        else if (!occupied && maintenance) begin
                            state <= DCACHE_FLUSH;
                            flushing <= 1'b1;
                            scan <= '0;
                        end
                    end

                    DCACHE_UPGRADE: begin
                        if (!coherence.upgrade_wait) begin
                            state <= DCACHE_IDLE;
                            installing <= 1'b1;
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
                            memory_request_r.data <= transfer[next_beat];
                            if (next_beat == LAST) begin
                                state <= DCACHE_WB_HIGH;
                            end
                        end
                    end

                    DCACHE_FILL_LOW, DCACHE_FILL_HIGH: begin
                        if (!cache_bus.data_wait) begin
                            transfer[beat] <= cache_bus.data_read_data;
                            if (fill_error || state == DCACHE_FILL_HIGH) begin
                                state <= DCACHE_IDLE;
                                memory_request_r <= '0;
                                failed <= fill_error;
                                installing <= !fill_error;
                                shared_fill <= coherence.shared;
                            end
                            else begin
                                beat <= next_beat;
                                memory_request_r.address <= memory_request_r.address + 1'b1;
                                if (next_beat == LAST) begin
                                    state <= DCACHE_FILL_HIGH;
                                end
                            end
                        end
                    end

                    DCACHE_FLUSH: begin
                        if (!snoop_busy && !dirty) begin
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
            assign cache[idx].frames[way] = '{state: states[idx][way], tag: tags[idx][way], data: lines[idx][way]};
        end
    end

    always @(posedge clk) begin
        if (n_rst && accepted && port.posted) begin
            assert (port.write && !port.lock && memory_map_pkg::is_reservable(port.address))
            else begin
                $fatal(1, "Posted request must be an unlocked write to installed RAM");
            end
        end
    end
`endif
endmodule
