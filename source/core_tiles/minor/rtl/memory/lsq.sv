`ifndef LSQ_SV
`define LSQ_SV

`include "pipeline_pkg.vh"
`include "dcache_if.vh"
`include "memory_map_pkg.vh"
`include "trap_causes_pkg.vh"
`include "coherence_pkg.vh"

// Load/store queue between execute and a probed data cache (dcache_if.vh),
// timed like gem5 MinorCPU's LSQ (src/cpu/minor/lsq.cc). Its limits and its
// order within a cycle are exactly gem5's: the requests queue (REQUESTS), the
// transfers queue (TRANSFERS), the store buffer (BUFFER_SLOTS) and at most two
// accesses in the memory system; lsq.step() (retry the requests head, then
// send up to two buffered stores) runs before execute's commit, which may push
// one request that is placed in the same cycle. One answer commits per cycle;
// finished wrong-stream accesses ahead of it leave in the same cycle.
//
// The model sees the cache as gem5 does with a two-cycle hit: a cycle's sends
// are the requests-head retry, then the buffered stores, then execute's push,
// and the cache looks them up in that order, one per cycle. The first send of
// G is probed in G (from the address adder when execute pushes it that cycle)
// and enabled in G+1; a load that hits then drives result and shows on response
// from G+2, and a store that hits frees its slot in G+2. The second send is one
// cycle behind, as gem5's cache returns one response per cycle.
//
// A cache that defers a miss (dcache_if.vh) frees the port for the next send,
// so two misses, or a miss and the hits sent after it, proceed together. A
// deferred load completes, and a deferred store frees its slot, in the cycle
// after its completion. A hit that shares its edge with a completion follows it
// by one cycle. When one of two sends of a cycle hits and the other misses, the
// cache answers both at once through next_*, so neither waits for the other's
// lookup. With a cache that never defers, a miss holds the port and the
// accesses behind it.
//
// A device access (an address outside installed RAM) starts only when its
// instruction heads the in-flight queue on the current stream and every
// committed store has reached the cache; its fault returns on response, as
// gem5 does for strictly ordered accesses. A store to installed RAM waits in
// the transfers queue until commit, then in the store buffer until its slot
// frees. A load takes its bytes from the youngest overlapping buffered store
// when that store covers them and waits while it covers them partly.
//
// Parameters: REQUESTS, TRANSFERS and BUFFER_SLOTS are gem5's
// executeLSQRequestsQueueSize, executeLSQTransfersQueueSize and
// executeLSQStoreBufferSize, each from 1 to COUNT_MOST. FORWARD_LAT is 0 (a
// covered load completes in the cycle execute pushes it) or 1 (it completes
// from a register one cycle later).
//
// Execute side (spec: execute's memory ports):
// - request is accepted in a cycle with request_ready. request_ready and
//   response depend only on registers, including stream, head_valid and
//   head_tag, which must be execute's registers. Like gem5's findResponse
//   after lsq.step(), response can show the requests head in the cycle step
//   places it, when the transfers queue is empty and it completes at once.
// - squashed counts the finished wrong-stream accesses at the transfers head,
//   and behind them a wrong-stream requests head that step moves this cycle,
//   from registers and stream. Execute removes the oldest drop of them in any
//   cycle, beside the answer behind them. The oldest request_drop of them
//   precede the request in its commit order; it depends only on registers, and
//   drop covers it in a cycle that pushes.
// - Execute takes at most one answer per cycle, from response or immediate,
//   whether it commits or discards it. It pops response only in a cycle that
//   also drops every squashed access, because response is the one behind them.
// - request_first gives the request's place in execute's commit order: high
//   when it precedes this cycle's commit or discard, so the access is placed
//   against the queues and store buffer as step left them, less request_drop
//   accesses; low when the pop comes first, so the placement sees the pop's
//   effect.
// - immediate tells what would happen if execute pushed the access request
//   presents now: it depends on registers and request's access fields, never
//   on request.valid. It is valid only when every access in the two queues is
//   squashed and that access would be accepted and complete at once: with a
//   free transfers entry after request_drop leave, a store with a free buffer
//   slot, a misaligned access,
//   or, when FORWARD_LAT is 0, a covered load with no squashed store left ahead
//   of it. Execute takes immediate only in a cycle that drops every squashed
//   access, as gem5's commit loop discards them first. A pushed access
//   without immediate enters the queues and later completes on response. Both
//   are never valid together; commit or discard pops response, or immediate in
//   a cycle that pushes, and a committed store enters the store buffer.
// - result carries a current-stream load's value at most once, no later than
//   the cycle execute pops the load: in the cycle the cache hits, or from
//   registers while the load waits in the transfers queue. With FORWARD_LAT 0 a
//   covered load that step places drives it in that cycle, from the store
//   buffer. It drives it earlier, from the requests head, while a store in the
//   transfers queue holds it there and the youngest such store covers it; that
//   store commits before the load moves, so both take the same bytes.
//   A load popped through immediate drives no result; its value is the
//   record's load_value.
// - idle is gem5's !accessesInFlight(): no device access is in the memory
//   system or waiting to be popped, and step starts none this cycle. It
//   depends only on registers, hold, stream, head_valid and head_tag, so
//   execute can gate an interrupt on it: a device access that starts is
//   always popped before an interrupt is taken.
//
// System side: hold stops loads and device accesses from being sent while sent
// accesses finish and committed stores keep draining; drained means the store
// buffer is empty and the cache has no access. Raise clean or halt only with
// hold high and drained, and hold through clean_done. clean, clean_done, halt,
// flushed and the write-back error report pass through dcache_if.
//
// Store faults: a store traps in place of retiring when its response or
// immediate carries a fault. A misaligned store always does. A store outside
// installed RAM is performed before it commits: it returns a fault only when
// the cache completes it with access_fault, and a device store that completes
// without one retires normally. A store to installed RAM commits when it
// enters the store buffer, as in gem5, and the cache sees its write later. If
// the cache completes that write with access_fault, the store has retired: it
// is dropped and its line goes out on writeback_failed, as a cache reports a
// lost queued store. Bind a data component that completes every store to
// installed RAM with hit, as a cache with a store queue does, to keep
// dcache_if.vh's rule that an access fault traps. With a component that
// passes fabric write errors or failed store refills on as access_fault (an
// uncached transport, a cache without a store queue), software must accept
// these errors through the lost-write report instead of a trap.
//
// clk rising edge; n_rst asynchronous, active low, empties every queue.
module lsq
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
#(
    parameter int REQUESTS = LSQ_REQUESTS,
    parameter int TRANSFERS = LSQ_TRANSFERS,
    parameter int BUFFER_SLOTS = STORE_BUFFER,
    parameter int FORWARD_LAT = LSQ_FORWARD_LAT,
    parameter bit SPLIT_RESPONSE_COMMIT = 1'b0,
    parameter bit HAS_OFFSET = 1'b1
) (
    input logic clk,
    input logic n_rst,
    input stream_t stream,
    input memory_fire_t request,
    input logic request_first,
    input logic [$clog2(TRANSFERS+1)-1:0] request_drop, // at most squashed
    output logic request_ready,
    output memory_response_t response,
    output memory_response_t immediate,
    output logic [$clog2(TRANSFERS+1)-1:0] squashed,
    input logic [$clog2(TRANSFERS+1)-1:0] drop, // at most squashed
    input logic commit,
    input logic discard,
    input logic response_commit, // commit decision evaluated with immediate.valid = 0; read when SPLIT_RESPONSE_COMMIT
    input logic response_discard, // discard decision evaluated with immediate.valid = 0; read when SPLIT_RESPONSE_COMMIT
    output result_t result,
    output logic bypass_cache_valid, // cache-hit load delivers on result
    output logic bypass_cache_live, // the load of bypass_cache_tag can deliver this cycle; before dcache.hit
    output tag_t bypass_cache_tag, // registered tag of the port load
    output word_t bypass_cache_value, // cache-hit load value, independent of dcache.hit
    output word_t bypass_owed_value, // registered owed-load value
    output logic bypass_owed_valid, // an owed current-stream load exists
    output tag_t bypass_owed_tag, // tag of that owed load
    input logic head_valid,
    input tag_t head_tag,
    output logic idle,
    output logic drained,
    input logic hold,
    input logic clean,
    output logic clean_done,
    input logic halt,
    output logic flushed,
    output logic writeback_failed,
    output word_t writeback_failed_line,
    dcache_if.hart dcache
);
    localparam word_t LINE_MASK = ~word_t'((1 << coherence_pkg::LINE_OFFSET_W) - 1);

    if (!(in_range(REQUESTS, 1, COUNT_MOST) && in_range(TRANSFERS, 1, COUNT_MOST) &&
            in_range(BUFFER_SLOTS, 1, COUNT_MOST))) begin : queue_sizes
        $fatal(1, "LSQ_REQUESTS (%0d), LSQ_TRANSFERS (%0d) and STORE_BUFFER (%0d) must be from 1 to %0d", REQUESTS,
            TRANSFERS, BUFFER_SLOTS, COUNT_MOST);
    end

    if (FORWARD_LAT != 0 && FORWARD_LAT != 1) begin : forward_latency
        $fatal(1, "LSQ_FORWARD_LAT (%0d) must be 0 or 1", FORWARD_LAT);
    end

    typedef enum logic [1:0] {
        TRANSFER_COMPLETE, // response ready: data, a fault, or skipped without an access
        TRANSFER_BUFFERED, // store to installed RAM waiting for commit (gem5 StoreToStoreBuffer)
        // In the memory system, holding one of its two places until the edge at
        // which the cache completes it, or one more edge (held).
        TRANSFER_SENT
    } transfer_state_t;

    // A request as execute pushes it, with its address resolved.
    typedef struct packed {
        tag_t tag;
        stream_t stream;
        logic store;
        logic device; // outside installed RAM: at the head only, never buffered
        logic misaligned;
        access_size_t size;
        logic load_unsigned;
        word_t address; // original byte address
        // Bytes in their lanes of address & ~3. A store's other bytes are
        // zero; a load has its bytes from forwarding or the cache's hit on.
        word_t word;
    } access_t;

    // Progress of a transfers entry. All zero while the entry is empty.
    typedef struct packed {
        transfer_state_t state;
        logic device_sent; // a device access went to memory (gem5 issuedToMemory)
        logic skipped; // wrong stream before any access: no memory effect
        logic fault;
        logic result_due; // covered load whose value has not been on result
        logic held; // hit beside another access's completion; complete from the next edge
    } status_t;

    typedef struct packed {
        word_t address;
        access_size_t size;
        logic [3:0] lanes;
        word_t word; // bytes in their lanes
    } buffered_store_t;

    // How a store's bytes meet a load's.
    typedef struct packed {
        logic overlaps; // they share a byte
        logic covers; // the store holds every byte of the load
    } relation_t;

    // The youngest buffered store that overlaps a load.
    typedef struct packed {
        logic overlaps; // there is one
        logic covers; // there is one and it holds every byte of the load
        word_t word; // with overlaps: its bytes in their lanes
    } forward_t;

    typedef struct packed {
        logic moves; // leaves the requests queue for the transfers tail this cycle
        logic performs; // neither skipped nor faulting
        logic skipped;
        logic fault;
        logic stores; // a store for the store buffer: TRANSFER_BUFFERED
        logic forwards; // takes its bytes from a buffered store
        logic sends; // goes to the memory system: TRANSFER_SENT
        logic sends_device; // as a device access
    } placement_t;

    // What an access execute pushes this cycle does.
    typedef struct packed {
        logic moves; // enters the transfers queue at once; otherwise the requests queue
        logic sends; // goes to the memory system
        logic probes; // takes the cache probe
        logic forwards; // takes its bytes from a buffered store
    } push_view_t;

    // An access on its way to the cache, and the entry its completion updates.
    typedef struct packed {
        logic valid;
        logic write;
        logic buffered; // a store-buffer write; otherwise a transfers entry
        logic [TRANSFERS-1:0] transfer_slot; // one-hot
        logic [BUFFER_SLOTS-1:0] buffer_slot; // one-hot
        word_t address;
        access_size_t size;
        logic load_unsigned;
        word_t data; // low-packed store data
    } port_t;

    // An access the cache deferred.
    typedef struct packed {
        logic valid;
        logic buffered;
        logic [TRANSFERS-1:0] transfer_slot;
        logic [BUFFER_SLOTS-1:0] buffer_slot;
        word_t address;
        access_size_t size;
        logic load_unsigned;
    } missed_t;

    function automatic logic [3:0] byte_lanes(input logic [1:0] offset, input access_size_t size);
        case (size)
            ACCESS_BYTE: begin
                return 4'b0001 << offset;
            end

            ACCESS_HALF: begin
                return 4'b0011 << offset;
            end

            default: begin
                return 4'b1111;
            end
        endcase
    endfunction

    function automatic word_t lane_bits(input logic [3:0] lanes);
        word_t bits;
        for (int lane = 0; lane < 4; lane++) begin
            bits[8*lane +: 8] = {8{lanes[lane]}};
        end
        return bits;
    endfunction

    function automatic logic is_misaligned(input logic [1:0] offset, input access_size_t size);
        case (size)
            ACCESS_WORD: begin
                return offset != 2'b00;
            end

            ACCESS_HALF: begin
                return offset[0];
            end

            default: begin
                return 1'b0;
            end
        endcase
    endfunction

    // low holds the loaded bytes at bit 0.
    function automatic word_t extend_load(input word_t low, input access_size_t size, input logic load_unsigned);
        case (size)
            ACCESS_BYTE: begin
                return load_unsigned ? {24'b0, low[7:0]} : {{24{low[7]}}, low[7:0]};
            end

            ACCESS_HALF: begin
                return load_unsigned ? {16'b0, low[15:0]} : {{16{low[15]}}, low[15:0]};
            end

            default: begin
                return low;
            end
        endcase
    endfunction

    function automatic relation_t relate(input word_t store_address, input logic [3:0] store_lanes,
        input word_t load_address, input logic [3:0] load_lanes);
        relation_t relation;
        relation.overlaps = store_address[31:2] == load_address[31:2] && (store_lanes & load_lanes) != 4'b0;
        relation.covers = (load_lanes & ~store_lanes) == 4'b0;
        return relation;
    endfunction

    // The oldest of slots. younger[slot][other] says other is younger.
    function automatic logic [BUFFER_SLOTS-1:0] oldest(input logic [BUFFER_SLOTS-1:0] slots,
        input logic [BUFFER_SLOTS-1:0][BUFFER_SLOTS-1:0] younger);
        logic [BUFFER_SLOTS-1:0] found;
        for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
            found[slot] = slots[slot];
            for (int other = 0; other < BUFFER_SLOTS; other++) begin
                if (slots[other] && younger[other][slot]) begin
                    found[slot] = 1'b0;
                end
            end
        end
        return found;
    endfunction

    // gem5 canForwardDataToLoad: the youngest buffered store whose bytes
    // intersect the load's decides.
    function automatic forward_t search_buffer(input logic [BUFFER_SLOTS-1:0] overlaps,
        input logic [BUFFER_SLOTS-1:0] covers,
        input logic [BUFFER_SLOTS-1:0][BUFFER_SLOTS-1:0] younger, input buffered_store_t [BUFFER_SLOTS-1:0] slots);
        logic [BUFFER_SLOTS-1:0] youngest; // one-hot or zero: the slot whose store decides
        logic [BUFFER_SLOTS-1:0] supplied; // one bit of the word from each slot
        forward_t found;
        for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
            youngest[slot] = overlaps[slot] && (overlaps & younger[slot]) == '0;
        end
        found.overlaps = |overlaps;
        found.covers = |(youngest & covers);
        for (int index = 0; index < 32; index++) begin
            for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
                supplied[slot] = youngest[slot] && slots[slot].word[index];
            end
            found.word[index] = |supplied;
        end
        return found;
    endfunction

    // gem5 tryToSendToTransfers for the requests head. device_start says a
    // device access may begin now; memory_slot says the memory system has
    // room for one more access.
    function automatic placement_t place(input access_t access, input stream_t current_stream,
        input logic transfer_space, input logic store_in_transfers, input logic memory_slot,
        input logic overlaps, input logic covers, input logic device_start);
        placement_t placement;
        logic may_move;
        logic ordered; // an access that reads sees every older store in the buffer
        logic reads_ram;
        logic sends_load;
        placement.skipped = access.stream != current_stream;
        placement.fault = !placement.skipped && access.misaligned;
        placement.performs = !(placement.skipped || access.misaligned);
        may_move = transfer_space && placement.performs;
        // Loads wait until every older store has left for the store buffer,
        // so the buffer search sees them.
        ordered = access.store || !store_in_transfers;
        placement.stores = (access.store && !access.device) && may_move;
        reads_ram = (!access.store && !access.device && ordered) && may_move;
        placement.forwards = reads_ram && covers;
        sends_load = reads_ram && (memory_slot && !overlaps);
        placement.sends_device = ((access.device && ordered && memory_slot) && may_move) && device_start;
        placement.sends = sends_load || placement.sends_device;
        placement.moves = ((transfer_space && !placement.performs) || placement.stores) ||
            placement.sends_device || (placement.forwards || sends_load);
        return placement;
    endfunction

    // An access placed with transfers space can be popped in the same cycle.
    function automatic logic completes(input placement_t placement, input logic room);
        return (!placement.performs || (placement.stores && room)) || (placement.forwards && FORWARD_LAT == 0);
    endfunction

    function automatic transfer_state_t placed_state(input logic stores, input logic sends);
        if (stores) begin
            return TRANSFER_BUFFERED;
        end
        else if (sends) begin
            return TRANSFER_SENT;
        end
        else begin
            return TRANSFER_COMPLETE;
        end
    endfunction

    // access with a load's bytes; a store keeps its own.
    function automatic access_t with_bytes(input access_t access, input word_t bytes);
        access_t filled;
        filled = access;
        if (!access.store) begin
            filled.word = bytes;
        end
        return filled;
    endfunction

    function automatic word_t load_value(input access_t access);
        return extend_load(access.word >> (8 * access.address[1:0]), access.size, access.load_unsigned);
    endfunction

    function automatic memory_response_t make_response(input access_t access, input logic skipped,
        input logic fault);
        memory_response_t record;
        logic [3:0] lanes;
        logic performed;
        lanes = byte_lanes(access.address[1:0], access.size);
        performed = !fault && !skipped;
        record = '0;
        record.valid = 1'b1;
        record.tag = access.tag;
        record.store = access.store;
        record.fault = fault;
        record.address = access.address;
        if (fault && access.misaligned) begin
            record.fault_cause = access.store ? trap_causes_pkg::STORE_MISALIGNED[7:0]
                : trap_causes_pkg::LOAD_MISALIGNED[7:0];
        end
        else if (fault) begin
            record.fault_cause = access.store ? trap_causes_pkg::STORE_ACCESS_FAULT[7:0]
                : trap_causes_pkg::LOAD_ACCESS_FAULT[7:0];
        end

        if (performed && access.store) begin
            record.write_mask = lanes;
            record.write_value = access.word;
        end
        else if (performed) begin
            record.load_value = load_value(access);
            record.read_mask = lanes;
            record.read_value = access.word & lane_bits(lanes);
        end
        return record;
    endfunction

    // Queue state. Entry 0 of requests and transfers is the oldest and
    // occupied entries are contiguous from it, so a valid vector is also a
    // thermometer count. An access is written into the first free entry
    // before it is known to enter, so only valid entries hold meaning.
    access_t [REQUESTS-1:0] requests;
    logic [REQUESTS-1:0] request_valid;
    access_t [TRANSFERS-1:0] transfers;
    status_t [TRANSFERS-1:0] status;
    logic [TRANSFERS-1:0] transfer_valid;

    // A store enters the lowest free slot and is sent in age order. Slots free
    // in any order, because a hit can pass an older miss.
    buffered_store_t [BUFFER_SLOTS-1:0] buffer;
    logic [BUFFER_SLOTS-1:0] buffer_valid;
    logic [BUFFER_SLOTS-1:0] buffer_sent; // gem5 has sent the store to memory
    logic [BUFFER_SLOTS-1:0] buffer_held; // it hit beside another access's completion; its slot frees at this edge
    logic [BUFFER_SLOTS-1:0] buffer_lost; // the cache completed it with a fault; it no longer forwards
    logic [BUFFER_SLOTS-1:0][BUFFER_SLOTS-1:0] buffer_younger; // [slot][other]: other is younger than slot
    // Buffered stores against each requests entry, so the head's search
    // compares no address. overlaps is zero for an empty slot and a lost store.
    logic [REQUESTS-1:0][BUFFER_SLOTS-1:0] waiting_overlaps;
    logic [REQUESTS-1:0][BUFFER_SLOTS-1:0] waiting_covers;

    // gem5 numAccessesInMemorySystem, at most two: the sent transfers entries
    // and the sent stores whose slots are not yet free.
    logic one_in_memory; // at least one
    logic two_in_memory;
    port_t port; // enabled on the cache
    port_t queued; // sent behind it
    logic port_id; // port's access_id, the index of its missed entry if the cache defers it
    missed_t [1:0] missed;
    logic lost_pending; // a buffered store was lost and is not yet reported
    word_t lost_line;
    logic lost_behind; // another one was lost before that report
    word_t lost_behind_line;
    logic shown_lost; // writeback_failed_line shows shown_line, not the cache's line
    word_t shown_line;

    // Summaries of the registers at the start of the cycle, after the
    // responses that arrive in it (gem5 applies them before its tick).
    // *_first vectors are one-hot or zero.
    logic store_in_transfers; // gem5 numStoresInTransfers != 0
    logic owed_found; // a covered load still owes its result
    logic [TRANSFERS-1:0] owed_first; // the oldest such load
    logic device_in_memory; // gem5 numAccessesIssuedToMemory != 0
    logic [BUFFER_SLOTS-1:0] insert_slot; // one-hot, the slot the next committed store takes
    logic buffer_room; // gem5 storeBuffer.canInsert()
    logic cache_idle; // the cache has no access of this LSQ
    logic [BUFFER_SLOTS-1:0] buffer_unsent; // stores the buffer has not sent
    logic [BUFFER_SLOTS-1:0] unsent_first;
    logic [BUFFER_SLOTS-1:0] unsent_second;

    always_comb begin : summarize_transfers
        logic [TRANSFERS-1:0] stores;
        logic [TRANSFERS-1:0] devices;
        logic [TRANSFERS-1:0] owing;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            stores[entry] = transfer_valid[entry] && transfers[entry].store;
            devices[entry] = status[entry].device_sent;
            owing[entry] = status[entry].result_due && transfers[entry].stream == stream;
        end
        store_in_transfers = |stores;
        device_in_memory = |devices;
        owed_found = |owing;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            owed_first[entry] = owing[entry] && (owing & ~({TRANSFERS{1'b1}} << entry)) == '0;
        end
    end

    assign insert_slot = ~buffer_valid & (buffer_valid + BUFFER_SLOTS'(1));
    assign buffer_room = !(&buffer_valid);
    assign buffer_unsent = buffer_valid & ~buffer_sent;
    assign unsent_first = oldest(buffer_unsent, buffer_younger);
    assign unsent_second = oldest(buffer_unsent & ~unsent_first, buffer_younger);
    assign cache_idle = !(port.valid || queued.valid || missed[0].valid || missed[1].valid);

    logic port_opens; // the port takes a probed access at this edge
    logic port_done; // an access on the cache, answered, completes at this edge
    logic queued_leaves; // the cache takes the queued access along with the port's
    port_t answered; // the port's access, or the queued one that hits beside its miss
    logic answered_hit;
    word_t answered_word;

    assign port_opens = !port.valid || dcache.hit || dcache.deferred;
    assign port_done = dcache.next_hit || (port.valid && (dcache.hit || dcache.access_fault));
    assign queued_leaves = dcache.next_hit || dcache.next_deferred;
    assign answered = dcache.next_hit ? queued : port;
    assign answered_hit = dcache.hit || dcache.next_hit;
    assign answered_word = dcache.next_hit ? dcache.next_read_data : dcache.read_data;

    // gem5 lsq.step(): retry the requests head, then let the store buffer send.
    access_t head_request;
    forward_t head_forward;
    placement_t step_placement;
    logic head_device_start; // the requests head may start a device access now
    logic step_move;
    logic step_send; // the requests head goes to the cache this cycle
    logic [BUFFER_SLOTS-1:0] buffer_send; // gem5 storeBuffer.step() sends these slots
    logic sends_one; // step sends at least one access
    logic sends_two;

    assign head_request = requests[0];
    assign head_forward = search_buffer(waiting_overlaps[0], waiting_covers[0], buffer_younger, buffer);
    // Single-slice truth table for head_forward.covers when BUFFER_SLOTS <= 5
    // cuts waiting_overlaps[0] -> step_placement -> response.valid depth.
    logic head_covers_fast;

    if (BUFFER_SLOTS <= 5) begin : fast_head_covers
        localparam int HEAD_COVER_ENTRIES = 1 << BUFFER_SLOTS;
        logic [HEAD_COVER_ENTRIES-1:0] head_covers_lut;

        always_comb begin
            for (int m = 0; m < HEAD_COVER_ENTRIES; m++) begin
                logic [BUFFER_SLOTS-1:0] ov;
                logic [BUFFER_SLOTS-1:0] yng;

                ov = BUFFER_SLOTS'(m);
                for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
                    yng[slot] = ov[slot] && (ov & buffer_younger[slot]) == '0;
                end
                head_covers_lut[m] = |(yng & waiting_covers[0]);
            end
        end

        assign head_covers_fast = head_covers_lut[waiting_overlaps[0]];
    end
    else begin : generic_head_covers
        assign head_covers_fast = head_forward.covers;
    end
    // A device access also waits for an idle cache, so it never queues
    // behind a speculative load, and follows every committed store.
    assign head_device_start = (head_tag == head_request.tag && buffer_valid == '0) &&
        (cache_idle && (head_valid && !hold));
    assign step_placement = place(head_request, stream, request_valid[0] && !transfer_valid[TRANSFERS-1],
        store_in_transfers, !two_in_memory && !hold, |waiting_overlaps[0], head_covers_fast, head_device_start);
    assign step_move = step_placement.moves;
    assign step_send = step_placement.sends;

    // The memory limit of two also keeps the buffer within gem5's
    // executeLSQMaxStoreBufferStoresPerCycle = 2.
    // A store waits while a lost-store report does, so that the reports of the
    // accesses already sent fit their two entries.
    assign buffer_send = ((unsent_first & {BUFFER_SLOTS{!two_in_memory && !(one_in_memory && step_send)}}) |
        (unsent_second & {BUFFER_SLOTS{!one_in_memory && !step_send}})) & {BUFFER_SLOTS{!lost_pending}};
    assign sends_one = step_send || buffer_send != '0;
    assign sends_two = (step_send && buffer_send != '0) || (buffer_send & unsent_second) != '0;

    // The queues as step leaves them, before execute's pop and push. The
    // entry step moves follows the transfers entries, so whichever response
    // execute pops, the queue's head or the entry step moved into an empty
    // queue, is staged entry 0 and the pop is a shift by one.
    logic [TRANSFERS:0] step_slot; // one-hot, the first free transfers entry
    logic head_skipped; // step moves a wrong-stream requests head, which is then finished
    logic [TRANSFERS-1:0] staged_valid;
    logic [TRANSFERS-1:0] staged_stores;
    logic [REQUESTS-1:0] staged_request_valid;
    access_t [REQUESTS-1:0] staged_requests;

    assign step_slot = {transfer_valid, 1'b1} & ~{1'b0, transfer_valid};
    assign head_skipped = request_valid[0] && head_request.stream != stream && !transfer_valid[TRANSFERS-1];
    assign staged_valid = transfer_valid | (step_slot[TRANSFERS-1:0] & {TRANSFERS{step_move}});
    assign staged_request_valid = step_move ? request_valid >> 1 : request_valid;

    for (genvar entry = 0; entry < TRANSFERS; entry++) begin : staged_store
        assign staged_stores[entry] = transfer_valid[entry] ? transfers[entry].store
            : step_move && step_slot[entry] && head_request.store;
    end

    for (genvar entry = 0; entry < REQUESTS; entry++) begin : staged_request
        localparam int BEHIND = entry + 1 < REQUESTS ? entry + 1 : entry;
        assign staged_requests[entry] = step_move ? requests[BEHIND] : requests[entry];
    end

    logic [TRANSFERS-1:0] squash; // a thermometer code of squashed

    always_comb begin : find_squashed
        logic leading;
        leading = 1'b1;
        squashed = '0;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            leading = leading && ((transfer_valid[entry] && transfers[entry].stream != stream &&
                (status[entry].state == TRANSFER_COMPLETE ||
                (status[entry].state == TRANSFER_BUFFERED && buffer_room))) ||
                (head_skipped && step_slot[entry]));
            squash[entry] = leading;
            squashed = squashed + ($clog2(TRANSFERS+1))'(leading);
        end
    end

    // gem5 findResponse, which runs after lsq.step(): the first entry behind
    // the squashed ones when complete or a store the buffer can take now, or,
    // with none there, the current-stream requests head that step places that
    // way this cycle.
    // An access that completes at once needs no memory slot, so that placement
    // leaves out the rest of step's decision.
    logic shown_valid; // a transfers entry follows the squashed ones
    access_t shown;
    status_t shown_status;
    placement_t head_alone; // the requests head placed behind the transfers entries
    access_t step_access; // the requests head as it enters the transfers queue
    access_t response_access;
    logic response_stores; // the response is a store for the store buffer

    always_comb begin : select_shown
        shown_valid = 1'b0;
        shown = '0;
        shown_status = '0;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            if (transfer_valid[entry] && !squash[entry] && (entry == 0 || squash[entry > 0 ? entry - 1 : 0])) begin
                shown_valid = 1'b1;
                shown = shown | transfers[entry];
                shown_status = shown_status | status[entry];
            end
        end
    end

    assign head_alone = place(head_request, stream, !transfer_valid[TRANSFERS-1], store_in_transfers, 1'b0,
        |waiting_overlaps[0], head_covers_fast, 1'b0);
    assign step_access = with_bytes(head_request, head_forward.word);

    // The youngest store in the transfers queue. It is in the store buffer in the
    // cycle after its commit, when the requests head moves, so a load that it
    // covers is sure to take its bytes. An older covering store gives no such
    // promise, because its slot can free first.
    access_t holding_store;
    logic store_holds; // it exists on the current stream and commits unless the stream changes
    relation_t holding_relation; // with the requests head
    logic head_early; // the requests head is a load sure to take holding_store's bytes
    logic head_shown; // the requests head has driven result

    always_comb begin : find_holding_store
        holding_store = transfers[0];
        store_holds = 1'b0;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            if (transfer_valid[entry] && transfers[entry].store) begin
                holding_store = transfers[entry];
                store_holds = status[entry].state == TRANSFER_BUFFERED && transfers[entry].stream == stream;
            end
        end
    end

    assign holding_relation = relate(holding_store.address, byte_lanes(holding_store.address[1:0], holding_store.size),
        head_request.address, byte_lanes(head_request.address[1:0], head_request.size));
    assign head_early = store_holds && holding_relation.overlaps && holding_relation.covers &&
        request_valid[0] && head_request.stream == stream &&
        !(head_request.store || head_request.device || head_request.misaligned);
    assign response_access = shown_valid ? shown : step_access;

    always_comb begin : response_record
        response = make_response(response_access, shown_valid ? shown_status.skipped : head_alone.skipped,
            shown_valid ? shown_status.fault : head_alone.fault);
        if (shown_valid) begin
            response.valid = shown_status.state == TRANSFER_COMPLETE ||
                (shown_status.state == TRANSFER_BUFFERED && buffer_room);
        end
        else begin
            response.valid = request_valid[0] && !transfer_valid[TRANSFERS-1] && !head_skipped &&
                completes(head_alone, buffer_room);
        end
    end

    assign response_stores = buffer_room && (shown_valid ? shown_status.state == TRANSFER_BUFFERED
        : request_valid[0] && head_alone.stores);

    // The access execute presents. When HAS_OFFSET is 0, execute supplies the
    // resolved byte address directly on request.base without a second adder.
    word_t push_address;
    access_t push_request;
    logic [3:0] push_lanes;
    logic [3:0] response_lanes;
    (* max_fanout = 16 *) logic [BUFFER_SLOTS-1:0] push_overlaps; // with the store buffer at the start of the cycle
    logic [BUFFER_SLOTS-1:0] push_covers;
    logic [BUFFER_SLOTS-1:0] push_youngest; // one-hot or zero: youngest overlapping buffered store
    (* keep = "true" *) word_t [BUFFER_SLOTS-1:0] buffer_push_load_val;
    word_t push_fast_load_value;
    forward_t push_forward;
    relation_t committing_relation; // with the store that response shows
    logic committing_overlaps; // that store can commit now and overlaps

    assign push_address = HAS_OFFSET ? (request.base + request.offset) : request.base;
    assign push_lanes = byte_lanes(push_address[1:0], request.size);
    assign response_lanes = byte_lanes(response_access.address[1:0], response_access.size);

    always_comb begin : resolve_push
        push_request.tag = request.tag;
        push_request.stream = request.stream;
        push_request.store = request.store;
        push_request.device = !memory_map_pkg::is_reservable(push_address);
        push_request.misaligned = is_misaligned(push_address[1:0], request.size);
        push_request.size = request.size;
        push_request.load_unsigned = request.load_unsigned;
        push_request.address = push_address;
        push_request.word = (request.store_data << (8 * push_address[1:0])) & lane_bits(push_lanes);
    end

    for (genvar slot = 0; slot < BUFFER_SLOTS; slot++) begin : push_relation
        logic slot_active;

        // Fold valid/lost/byte-lane overlap into the 31-bit equality comparator
        // so push_overlaps exits straight from the carry chain.
        assign slot_active = buffer_valid[slot] && !buffer_lost[slot] &&
            (buffer[slot].lanes & push_lanes) != 4'b0;
        assign push_overlaps[slot] = {slot_active, push_address[31:2]} == {1'b1, buffer[slot].address[31:2]};
        assign push_covers[slot] = (push_lanes & ~buffer[slot].lanes) == 4'b0;
        // Pre-shift and sign/zero-extend each buffered store using only the low
        // two address bits in parallel with the upper address comparators.
        assign buffer_push_load_val[slot] = extend_load(buffer[slot].word >> (8 * push_address[1:0]),
            request.size, request.load_unsigned);
    end

    // immediate needs both queues empty once the squashed accesses leave, a
    // squashed requests head among them, so the presented access meets no older access but the buffered stores. Keep covers_lut dependent only on
    // registers and push_lanes so push_covers_fast maps to a single MUXF8 slice
    // lookup, then combine with kept imm_without_forward and imm_reads_ram in
    // one LUT3.
    logic queues_empty; // after the squashed accesses leave
    logic [TRANSFERS-1:0] ahead; // staged entries that leave before the push: a thermometer code of request_drop
    logic push_space; // a transfers entry is free once they left
    logic stores_ahead; // a store stays when they left
    placement_t push_alone; // the presented access placed into empty queues
    (* keep = "true" *) logic imm_without_forward;
    (* keep = "true" *) logic imm_reads_ram;
    logic push_covers_fast;
    (* max_fanout = 16 *) logic immediate_valid_fast;

    always_comb begin : find_ahead
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            ahead[entry] = int'(request_drop) > entry;
        end
    end

    assign queues_empty = (!request_valid[0] || (head_skipped && (request_valid >> 1) == '0)) &&
        (transfer_valid & ~squash) == '0;
    assign push_space = ahead[0] || !staged_valid[TRANSFERS-1];
    assign stores_ahead = (staged_stores & ~ahead) != '0;
    // push_alone reads only skipped/fault/performs/stores, which do not depend
    // on push_forward; passing zeros keeps push_overlaps off imm_without_forward.
    assign push_alone = place(push_request, stream, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0);
    assign imm_without_forward = queues_empty && push_space &&
        (!push_alone.performs || (push_alone.stores && buffer_room));
    assign imm_reads_ram = (FORWARD_LAT == 0) && queues_empty && push_space && !stores_ahead &&
        push_alone.performs && !push_request.store && !push_request.device;

    if (BUFFER_SLOTS <= 5) begin : fast_push_covers
        localparam int COVER_ENTRIES = 1 << BUFFER_SLOTS;
        logic [COVER_ENTRIES-1:0][3:0] youngest_lanes_lut;
        logic [3:0] youngest_lanes;

        always_comb begin
            for (int m = 0; m < COVER_ENTRIES; m++) begin
                logic [BUFFER_SLOTS-1:0] ov;
                logic [BUFFER_SLOTS-1:0] yng;
                logic [3:0] lanes_m;

                ov = BUFFER_SLOTS'(m);
                lanes_m = 4'b0;
                for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
                    yng[slot] = ov[slot] && (ov & buffer_younger[slot]) == '0;
                    if (yng[slot]) begin
                        lanes_m = lanes_m | buffer[slot].lanes;
                    end
                end
                youngest_lanes_lut[m] = lanes_m;
            end
        end

        assign youngest_lanes = youngest_lanes_lut[push_overlaps];
        assign push_covers_fast = (push_lanes & ~youngest_lanes) == 4'b0;
    end
    else begin : generic_push_covers
        assign push_covers_fast = push_forward.covers;
    end

    assign immediate_valid_fast = imm_without_forward || (imm_reads_ram && push_covers_fast);

    always_comb begin : push_search
        logic [BUFFER_SLOTS-1:0] supplied;
        logic [BUFFER_SLOTS-1:0] fast_bits;

        for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
            push_youngest[slot] = push_overlaps[slot] && (push_overlaps & buffer_younger[slot]) == '0;
        end
        push_forward.overlaps = |push_overlaps;
        push_forward.covers = |(push_youngest & push_covers);
        for (int index = 0; index < 32; index++) begin
            for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
                supplied[slot] = push_youngest[slot] && buffer[slot].word[index];
                fast_bits[slot] = push_youngest[slot] && buffer_push_load_val[slot][index];
            end
            push_forward.word[index] = |supplied;
            push_fast_load_value[index] = |fast_bits;
        end
    end

    assign committing_relation = relate(response_access.address, response_lanes, push_address, push_lanes);
    assign committing_overlaps = response_stores && committing_relation.overlaps;

    always_comb begin : immediate_record
        immediate = make_response(with_bytes(push_request, push_forward.word), push_alone.skipped,
            push_alone.fault);
        // load_value is read only for non-faulting loads, so driving it
        // unconditionally from pre-extended store-buffer values keeps
        // push_forward.word -> extend_load off the commit writeback path.
        immediate.load_value = push_fast_load_value;
        immediate.valid = immediate_valid_fast;
    end

    // Execute's push, placed after lsq.step() as gem5's commit pushes it.
    // gem5's commit loop pops the response before or after the push in the same
    // cycle. When the pop comes first (request_first low), so do all squashed
    // accesses, and the placement sees it: the space it frees, the store it
    // removes, and, on a commit, that store's entry into the store buffer. When
    // the push comes first, the oldest request_drop squashed accesses have left
    // and the others still hold their entries: a load waits for a squashed
    // store among them. commit, discard, request_first and request.valid arrive
    // late in the cycle, so the placement is evaluated for each order from
    // registers and the presented access, and the late bits only select one.
    push_view_t push_view_first; // after request_drop squashed accesses left
    push_view_t push_view_committed; // after commit popped the response
    push_view_t push_view_discarded; // after discard popped the response
    push_view_t push_view;
    logic push_memory_slot; // the memory system has room for an access after step's sends
    logic push_port_free; // no older send waits for the port
    logic stores_behind_response;

    assign request_ready = !staged_request_valid[REQUESTS-1];
    assign push_memory_slot = !hold && !two_in_memory && !(one_in_memory && sends_one) && !sends_two;
    assign push_port_free = !queued.valid && !sends_one;
    assign stores_behind_response = ((staged_stores >> 1) & ~squash) != '0;

    function automatic push_view_t view_push(input placement_t placement, input logic heads_requests,
        input logic port_free);
        push_view_t view;
        view.moves = heads_requests && placement.moves;
        view.sends = heads_requests && placement.sends;
        view.probes = view.sends && port_free;
        view.forwards = placement.forwards;
        return view;
    endfunction

    // A device access is never placed at push: it starts from the requests
    // head in a later step, where head_device_start is decided from registers.
    always_comb begin : place_push
        push_view_first = view_push(place(push_request, stream, push_space, stores_ahead,
            push_memory_slot, push_forward.overlaps, push_forward.covers, 1'b0), !staged_request_valid[0],
            push_port_free);
        push_view_committed = push_view_first;
        push_view_discarded = push_view_first;
        if (response.valid) begin
            push_view_committed = view_push(place(push_request, stream, 1'b1, stores_behind_response,
                push_memory_slot, committing_overlaps || push_forward.overlaps,
                committing_overlaps ? committing_relation.covers : push_forward.covers, 1'b0),
                !staged_request_valid[0], push_port_free);
            push_view_discarded = view_push(place(push_request, stream, 1'b1, stores_behind_response,
                push_memory_slot, push_forward.overlaps, push_forward.covers, 1'b0),
                !staged_request_valid[0], push_port_free);
        end
    end

    // response.valid implies !queues_empty, which implies !immediate.valid, so
    // response-only pop decisions never depend on immediate.
    logic resp_commit;
    logic resp_discard;

    assign resp_commit = SPLIT_RESPONSE_COMMIT ? response_commit : commit;
    assign resp_discard = SPLIT_RESPONSE_COMMIT ? response_discard : discard;

    always_comb begin : order_push
        push_view = push_view_first;
        if (!request_first) begin
            if (resp_commit) begin
                push_view = push_view_committed;
            end
            else if (resp_discard) begin
                push_view = push_view_discarded;
            end
        end
    end

    logic popped; // execute pops response, the staged entry behind the squashed ones
    logic [$clog2(TRANSFERS+1)-1:0] leaving; // entries that leave the transfers head
    logic push_enters; // the pushed access enters the transfers queue
    logic push_waits; // the pushed access enters the requests queue
    logic push_sends;
    logic immediate_stores; // the presented access is a store that can commit at once
    logic buffer_insert; // a committed store enters the store buffer
    access_t inserted_store;

    assign popped = (resp_commit || resp_discard) && response.valid;
    assign leaving = popped ? drop + 1'b1 : drop;
    // An access execute pops through immediate enters no queue.
    assign push_enters = request.valid && push_view.moves && !((commit || discard) && immediate.valid);
    assign push_waits = request.valid && request_ready && !push_view.moves;
    assign push_sends = request.valid && push_view.sends;
    assign immediate_stores = queues_empty && push_space && buffer_room && push_alone.stores;
    assign buffer_insert = (resp_commit && response_stores) || (commit && request.valid && immediate_stores);
    assign inserted_store = queues_empty ? push_request : response_access;

    // Sends in gem5's order. The port takes them one per cycle; the memory limit
    // of two leaves at most one of them waiting, in queued. The pushed load is
    // known late, so it only fills in behind the sends that registers decide.
    port_t first_send;
    port_t second_send;
    port_t push_send;
    logic [TRANSFERS:0] push_slot; // one-hot, the first free staged entry, before the pop
    (* max_fanout = 16 *) logic use_push_load; // the pushed load goes straight to the port

    function automatic port_t send_store(input logic valid, input logic [BUFFER_SLOTS-1:0] slots,
        input buffered_store_t [BUFFER_SLOTS-1:0] stores);
        buffered_store_t store;
        port_t sent;
        store = '0;
        for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
            if (slots[slot]) begin
                store = store | stores[slot];
            end
        end
        sent = '0;
        sent.valid = valid;
        sent.write = 1'b1;
        sent.buffered = 1'b1;
        sent.buffer_slot = slots;
        sent.address = store.address;
        sent.size = store.size;
        sent.data = store.word >> (8 * store.address[1:0]);
        return sent;
    endfunction

    always_comb begin : order_sends
        second_send = send_store(sends_two, step_send ? unsent_first : unsent_second, buffer);
        if (step_send) begin
            first_send = '0;
            first_send.valid = 1'b1;
            first_send.write = head_request.store;
            first_send.transfer_slot = TRANSFERS'(step_slot >> leaving);
            first_send.address = head_request.address;
            first_send.size = head_request.size;
            first_send.load_unsigned = head_request.load_unsigned;
            first_send.data = head_request.word >> (8 * head_request.address[1:0]);
        end
        else begin
            first_send = send_store(buffer_send != '0, unsent_first, buffer);
        end

        push_send = '0;
        push_send.valid = push_sends;
        push_send.transfer_slot = TRANSFERS'(push_slot >> leaving);
        push_send.address = push_address;
        push_send.size = request.size;
        push_send.load_unsigned = request.load_unsigned;
    end

    // Factor push_overlaps == '0 out of all three placement views so late
    // push_overlaps enters use_push_load through one final LUT6 before
    // dcache.probe_address enters store_queue overlap comparison.
    logic probe_base;
    logic can_probe_first;
    logic can_probe_comm;
    logic can_probe_disc;
    logic can_probe_early;

    assign probe_base = !staged_request_valid[0] && push_port_free && push_memory_slot &&
        push_alone.performs && !push_request.store && !push_request.device;
    assign can_probe_first = probe_base && push_space && !stores_ahead;
    assign can_probe_disc = response.valid ? (probe_base && !stores_behind_response) : can_probe_first;
    assign can_probe_comm = response.valid ?
        (probe_base && !stores_behind_response && !committing_overlaps) : can_probe_first;
    assign can_probe_early = request.valid &&
        (!request_first && resp_commit ? can_probe_comm :
            (!request_first && resp_discard ? can_probe_disc : can_probe_first));
    assign use_push_load = can_probe_early && (push_overlaps == '0);

`ifndef SYNTHESIS
    always @(posedge clk or negedge n_rst) begin
        if (n_rst && use_push_load !== (request.valid && push_view.probes)) begin
            $fatal(1, "lsq: factored use_push_load disagrees with push_view.probes");
        end
    end
`endif

    assign dcache.probe_accept = queued.valid || first_send.valid || use_push_load;
    assign dcache.probe_address = use_push_load ? push_address :
        queued.valid ? queued.address : first_send.address;
    assign dcache.next_enable = queued.valid;
    assign dcache.next_write = queued.write;
    assign dcache.next_address = queued.address;
    assign dcache.next_size = queued.size;
    assign dcache.next_write_data = queued.data;
    assign dcache.probe_size = use_push_load ? request.size : queued.valid ? queued.size : first_send.size;
    assign dcache.defer_ready = 1'b1;
    assign dcache.access_id = port_id;

    assign dcache.read_enable = port.valid && !port.write;
    assign dcache.write_enable = port.valid && port.write;
    assign dcache.address = port.address;
    assign dcache.size = port.size;
    assign dcache.write_data = port.data;
    assign dcache.lock = 1'b0;
    assign dcache.clean = clean;
    assign dcache.halt = halt;
    assign clean_done = dcache.clean_done;
    assign flushed = dcache.flushed;

    missed_t finishing; // the deferred access that completes at this edge
    logic finishing_load; // it is a load with data

    always_comb begin
        finishing = missed[dcache.completion_id];
        finishing.valid = dcache.completion;
    end

    assign finishing_load = finishing.valid && !finishing.buffered && !dcache.completion_fault &&
        !cache_access.store;

    // result order: a load at the transfers head that still owes its result
    // (execute may pop it this cycle), then a deferred load's completion, then
    // the hit on the port, then the oldest load that owes its result, then the
    // covered load at the requests head. Data from
    // the cache that loses the bus completes owing its result, so every load
    // popped through response has had its result by its pop cycle. A head that
    // owes is the oldest that owes.
    access_t cache_access; // the transfers entry whose data the cache returns
    access_t owed_access;
    logic [TRANSFERS-1:0] cache_slot;
    logic head_result; // the access response shows drives result this cycle
    logic cache_result; // the cache's data drives it
    logic port_result; // from the hit on the port
    logic head_owes; // the requests head is a covered load that has yet to drive it
    logic due_found; // a load waits to drive it from registers
    access_t due_access; // that load: the oldest that owes, else the requests head
    logic head_drives; // the requests head drives it
    logic owed_result; // due_access drives it

    assign cache_slot = finishing.valid && !finishing.buffered ? finishing.transfer_slot : answered.transfer_slot;

    always_comb begin : select_result_entries
        cache_access = '0;
        owed_access = '0;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            if (cache_slot[entry]) begin
                cache_access = cache_access | transfers[entry];
            end

            if (owed_first[entry]) begin
                owed_access = owed_access | transfers[entry];
            end
        end
    end

    logic cache_can_bypass; // a load on the port delivers if it hits
    logic port_load;

    assign port_load = answered.valid && !answered.write && !(finishing.valid && !finishing.buffered);
    assign head_result = shown_status.result_due && shown.stream == stream;
    assign port_result = port_load && answered_hit && !head_result;
    assign cache_result = (finishing_load && !head_result) || port_result;
    assign head_owes = FORWARD_LAT == 0 && !head_shown && (step_placement.forwards || head_early);
    assign due_found = owed_found || head_owes;
    assign due_access = owed_found ? owed_access :
        with_bytes(head_request, head_early ? holding_store.word : head_forward.word);
    assign owed_result = due_found && !cache_result;
    assign head_drives = owed_result && !owed_found;

    // Precompute result_value for both values of dcache.hit so late dcache.hit
    // enters result.value through a single final 2:1 mux, and export a short
    // bypass_cache_valid alongside the registered tag of cache_access.
    (* max_fanout = 16 *) logic bypass_cache_valid_out;
    word_t cache_load_value;
    word_t owed_load_value;
    logic owed_no_cache;
    logic owed_if_miss;
    word_t result_val_if_hit;
    word_t result_val_if_miss;
    (* max_fanout = 16 *) word_t result_value_out;

    assign cache_can_bypass = port_load && !head_result && (cache_access.stream == stream);
    assign bypass_cache_valid_out = (cache_can_bypass && answered_hit) ||
        (finishing_load && !head_result && cache_access.stream == stream);
    assign bypass_cache_valid = bypass_cache_valid_out;
    assign bypass_cache_live = port_load || finishing_load;
    assign bypass_cache_tag = cache_access.tag;

    // Direct 1-LUT6 per-bit sign/zero extension from registered sizes avoids a
    // second LUT level on the load-use bypass path.
    word_t cache_word;
    access_size_t cache_size;
    logic cache_unsigned;
    (* max_fanout = 16 *) logic cache_sign7;
    (* max_fanout = 16 *) logic cache_sign15;

    assign cache_word = finishing_load ? dcache.completion_data : answered_word;
    assign cache_size = finishing_load ? finishing.size : answered.size;
    assign cache_unsigned = finishing_load ? finishing.load_unsigned : answered.load_unsigned;
    assign cache_sign7 = cache_word[7];
    assign cache_sign15 = cache_word[15];

    always_comb begin : extend_cache_load
        logic ext_byte_signed;
        logic ext_half_signed;
        logic is_byte;
        logic is_half;

        is_byte = cache_size == ACCESS_BYTE;
        is_half = cache_size == ACCESS_HALF;
        ext_byte_signed = !cache_unsigned && is_byte;
        ext_half_signed = !cache_unsigned && is_half;
        cache_load_value[7:0] = cache_word[7:0];
        for (int b = 8; b < 16; b++) begin
            cache_load_value[b] = is_byte ? (ext_byte_signed && cache_sign7) : cache_word[b];
        end
        for (int b = 16; b < 32; b++) begin
            cache_load_value[b] = is_byte ? (ext_byte_signed && cache_sign7) :
                (is_half ? (ext_half_signed && cache_sign15) : cache_word[b]);
        end
    end

    assign owed_load_value = load_value(due_access);
    assign owed_no_cache = head_result || (due_found && !port_load && !finishing_load);
    assign owed_if_miss = owed_no_cache || (due_found && !finishing_load);
    assign result_val_if_hit = owed_no_cache ? owed_load_value : cache_load_value;
    assign result_val_if_miss = owed_if_miss ? owed_load_value : cache_load_value;
    assign result_value_out = answered_hit ? result_val_if_hit : result_val_if_miss;
    assign bypass_cache_value = cache_load_value;
    assign bypass_owed_value = owed_load_value;
    assign bypass_owed_valid = due_found;
    assign bypass_owed_tag = due_access.tag;

    always_comb begin : result_bus
        result = '0;
        if (cache_result) begin
            result.valid = cache_access.stream == stream;
            result.tag = cache_access.tag;
        end
        else if (due_found) begin
            result.valid = 1'b1;
            result.tag = due_access.tag;
        end
        result.value = result_value_out;
    end

    logic own_report; // the lost-store report goes out this cycle

    assign own_report = lost_pending && !dcache.writeback_failed;
    assign writeback_failed = dcache.writeback_failed || own_report;
    assign writeback_failed_line = own_report ? lost_line :
        (shown_lost && !dcache.writeback_failed) ? shown_line : dcache.writeback_failed_line;

    // step_placement depends only on registers, stream, head_valid, head_tag and
    // hold, never on this cycle's request, commit or discard.
    assign idle = !(device_in_memory || step_placement.sends_device);
    assign drained = buffer_valid == '0 && cache_idle;

    // Next transfers queue. Everything but the selects by commit, discard,
    // request.valid and request_first is evaluated beside them, so each late
    // bit passes only through selects and enables.
    access_t push_access; // the pushed access as it enters the transfers queue
    status_t push_status;
    access_t [TRANSFERS-1:0] staged_transfers; // with this cycle's completions and step's entry
    status_t [TRANSFERS-1:0] staged_status;
    access_t [TRANSFERS-1:0] transfers_next;
    status_t [TRANSFERS-1:0] status_next;
    logic [TRANSFERS-1:0] transfer_valid_next;

    assign push_slot = {staged_valid, 1'b1} & ~{1'b0, staged_valid};

    always_comb begin : stage_transfers
        staged_transfers = transfers;
        staged_status = status;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            if (status[entry].held) begin
                staged_status[entry].state = TRANSFER_COMPLETE;
                staged_status[entry].held = 1'b0;
            end

            if (owed_result && owed_first[entry]) begin
                staged_status[entry].result_due = 1'b0;
            end

            if (answered.valid && !answered.buffered && answered.transfer_slot[entry]) begin
                // The word of a load is read only once the load completes
                // without a fault, so a miss may store any bytes here.
                if (!answered.write) begin
                    staged_transfers[entry].word = answered_word << (8 * answered.address[1:0]);
                end

                // gem5's cache returns one response per cycle, so a hit beside
                // a completion stays in the memory system for one more cycle.
                if (port_done) begin
                    if (dcache.completion) begin
                        staged_status[entry].held = 1'b1;
                    end
                    else begin
                        staged_status[entry].state = TRANSFER_COMPLETE;
                    end
                    staged_status[entry].fault = dcache.access_fault;
                    staged_status[entry].result_due = !answered.write && !dcache.access_fault && !port_result &&
                        transfers[entry].stream == stream;
                end
            end

            if (finishing.valid && !finishing.buffered && finishing.transfer_slot[entry]) begin
                if (!transfers[entry].store) begin
                    staged_transfers[entry].word = dcache.completion_data << (8 * finishing.address[1:0]);
                end
                staged_status[entry].state = TRANSFER_COMPLETE;
                staged_status[entry].fault = dcache.completion_fault;
                staged_status[entry].result_due = finishing_load && head_result &&
                    transfers[entry].stream == stream;
            end

            if (step_slot[entry]) begin
                staged_transfers[entry] = step_access;
                if (step_move) begin
                    staged_status[entry].state = placed_state(step_placement.stores, step_placement.sends);
                    staged_status[entry].device_sent = step_placement.sends_device;
                    staged_status[entry].skipped = step_placement.skipped;
                    staged_status[entry].fault = step_placement.fault;
                    staged_status[entry].result_due = step_placement.forwards && !(head_shown || head_drives);
                end
            end
        end
    end

    // A load that forwards enters after the store that response shows leaves;
    // committing_overlaps implies response.valid (!immediate.valid), so
    // resp_commit selects response_access.word without depending on immediate.
    always_comb begin : fill_push_entry
        push_access = with_bytes(push_request,
            resp_commit && committing_overlaps ? response_access.word : push_forward.word);
        push_status = '0;
        push_status.state = placed_state(push_alone.stores, push_view.sends);
        push_status.skipped = push_alone.skipped;
        push_status.fault = push_alone.fault;
        push_status.result_due = push_view.forwards;
    end

    always_comb begin : next_transfers
        logic [TRANSFERS-1:0] entry_slot; // push_slot after the pops
        transfers_next = staged_transfers;
        status_next = staged_status;
        for (int count = 1; count <= TRANSFERS; count++) begin
            if (int'(leaving) == count) begin
                for (int entry = 0; entry + count < TRANSFERS; entry++) begin
                    transfers_next[entry] = staged_transfers[entry+count];
                end
                status_next = staged_status >> (count * $bits(status_t));
            end
        end
        transfer_valid_next = staged_valid >> leaving;
        entry_slot = TRANSFERS'(push_slot >> leaving);
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            if (entry_slot[entry]) begin
                transfers_next[entry] = push_access;
                if (push_enters) begin
                    status_next[entry] = push_status;
                    transfer_valid_next[entry] = 1'b1;
                end
            end
        end
    end

    access_t [REQUESTS-1:0] requests_next;
    logic [REQUESTS-1:0] request_valid_next;
    logic [REQUESTS:0] wait_slot; // one-hot, the first free staged requests entry

    assign wait_slot = {staged_request_valid, 1'b1} & ~{1'b0, staged_request_valid};

    always_comb begin : next_requests
        requests_next = staged_requests;
        request_valid_next = staged_request_valid;
        for (int entry = 0; entry < REQUESTS; entry++) begin
            if (wait_slot[entry]) begin
                requests_next[entry] = push_request;
                request_valid_next[entry] = push_waits;
            end
        end
    end

    // A slot frees at the edge that completes its store, or one edge later when
    // the store hit beside another access's completion.
    logic [BUFFER_SLOTS-1:0] port_stores; // the cache completes this store on the port at this edge
    logic [BUFFER_SLOTS-1:0] finishing_stores; // and this deferred one
    logic [BUFFER_SLOTS-1:0] losing; // with a fault
    logic [BUFFER_SLOTS-1:0] freed; // slots that free at this edge
    buffered_store_t [BUFFER_SLOTS-1:0] buffer_next;
    logic [BUFFER_SLOTS-1:0] buffer_valid_next;
    logic [BUFFER_SLOTS-1:0][BUFFER_SLOTS-1:0] buffer_younger_next;

    assign port_stores = answered.buffer_slot & {BUFFER_SLOTS{port_done && answered.buffered}};
    assign finishing_stores = finishing.buffer_slot & {BUFFER_SLOTS{finishing.valid && finishing.buffered}};
    assign losing = (port_stores & {BUFFER_SLOTS{dcache.access_fault}}) |
        (finishing_stores & {BUFFER_SLOTS{dcache.completion_fault}});
    assign freed = buffer_held | finishing_stores | (port_stores & {BUFFER_SLOTS{!dcache.completion}});

    always_comb begin : next_buffer
        buffer_next = buffer;
        buffer_valid_next = buffer_valid & ~freed;
        buffer_younger_next = buffer_younger;
        for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
            if (insert_slot[slot]) begin
                buffer_next[slot] = '{
                    address: inserted_store.address,
                    size: inserted_store.size,
                    lanes: byte_lanes(inserted_store.address[1:0], inserted_store.size),
                    word: inserted_store.word
                };
                buffer_younger_next[slot] = '0;
            end
            else begin
                buffer_younger_next[slot] = buffer_younger[slot] | insert_slot;
            end
        end

        if (buffer_insert) begin
            buffer_valid_next = (buffer_valid & ~freed) | insert_slot;
        end
    end

    // A request that waits while response's store commits meets that store in
    // insert_slot; an immediate store leaves no request waiting.
    logic [REQUESTS-1:0][BUFFER_SLOTS-1:0] waiting_overlaps_next;
    logic [REQUESTS-1:0][BUFFER_SLOTS-1:0] waiting_covers_next;

    for (genvar entry = 0; entry < REQUESTS; entry++) begin : next_relations
        localparam int BEHIND = entry + 1 < REQUESTS ? entry + 1 : entry;
        relation_t inserted_relation;

        always_comb begin : relate_entry
            logic [BUFFER_SLOTS-1:0] overlaps;
            logic [BUFFER_SLOTS-1:0] covers;
            if (wait_slot[entry]) begin
                overlaps = push_overlaps;
                covers = push_covers;
                inserted_relation = committing_relation;
            end
            else begin
                overlaps = step_move ? waiting_overlaps[BEHIND] : waiting_overlaps[entry];
                covers = step_move ? waiting_covers[BEHIND] : waiting_covers[entry];
                inserted_relation = relate(response_access.address, response_lanes, staged_requests[entry].address,
                    byte_lanes(staged_requests[entry].address[1:0], staged_requests[entry].size));
            end
            overlaps = overlaps & ~(freed | losing);
            waiting_overlaps_next[entry] = overlaps;
            waiting_covers_next[entry] = covers;
            if (buffer_room) begin
                waiting_covers_next[entry] = (covers & ~insert_slot) |
                    (insert_slot & {BUFFER_SLOTS{inserted_relation.covers}});
            end
            if (buffer_insert && inserted_relation.overlaps) begin
                waiting_overlaps_next[entry] = overlaps | insert_slot;
            end
        end
    end

    // The accesses in the memory system at the next edge without the push.
    // Popped entries are complete or uncommitted, so a pop never changes it.
    logic one_stays;
    logic two_stay;

    always_comb begin : count_memory_accesses
        logic [TRANSFERS+BUFFER_SLOTS-1:0] in_memory;
        logic [TRANSFERS+BUFFER_SLOTS-1:0] behind_another;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            in_memory[entry] = staged_status[entry].state == TRANSFER_SENT;
        end
        in_memory[TRANSFERS +: BUFFER_SLOTS] = (buffer_sent | buffer_send) & ~freed;
        for (int access = 0; access < TRANSFERS + BUFFER_SLOTS; access++) begin
            behind_another[access] = in_memory[access] &&
                (in_memory & ~({(TRANSFERS + BUFFER_SLOTS){1'b1}} << access)) != '0;
        end
        one_stays = |in_memory;
        two_stay = |behind_another;
    end

    // transfer_slot in the next records addresses the queue after the pop.
    port_t port_next;
    port_t queued_next;
    missed_t [1:0] missed_next;
    logic port_id_next;

    always_comb begin : next_port
        port_t held_port;
        port_t held_queued;
        logic queued_stays;
        queued_stays = queued.valid && !queued_leaves;
        held_port = port;
        held_port.transfer_slot = port.transfer_slot >> leaving;
        held_queued = queued;
        held_queued.transfer_slot = queued.transfer_slot >> leaving;
        if (port_opens) begin
            port_next = queued_stays ? held_queued : first_send.valid ? first_send : push_send;
            queued_next = second_send.valid ? second_send : push_send;
            queued_next.valid = queued_stays ? first_send.valid || push_sends :
                second_send.valid || (first_send.valid && push_sends);
            if (queued_stays && first_send.valid) begin
                queued_next = first_send;
            end
        end
        else begin
            port_next = held_port;
            port_next.valid = !dcache.access_fault;
            queued_next = queued.valid ? held_queued : first_send.valid ? first_send : push_send;
        end
    end

    always_comb begin : next_missed
        port_t deferring; // what the cache defers on this edge
        deferring = dcache.next_deferred ? queued : port;
        for (int id = 0; id < 2; id++) begin
            missed_next[id] = missed[id];
            missed_next[id].transfer_slot = missed[id].transfer_slot >> leaving;
            if (dcache.completion && dcache.completion_id == 1'(id)) begin
                missed_next[id].valid = 1'b0;
            end

            if (port_id == 1'(id) && !missed[id].valid) begin
                missed_next[id].valid = port.valid && (dcache.deferred || dcache.next_deferred);
                missed_next[id].buffered = deferring.buffered;
                missed_next[id].transfer_slot = deferring.transfer_slot >> leaving;
                missed_next[id].buffer_slot = deferring.buffer_slot;
                missed_next[id].address = deferring.address;
                missed_next[id].size = deferring.size;
                missed_next[id].load_unsigned = deferring.load_unsigned;
            end
        end
        port_id_next = port_opens ? missed_next[0].valid : port_id;
    end

    always_ff @(posedge clk or negedge n_rst) begin : state
        if (!n_rst) begin
            requests <= '0;
            request_valid <= '0;
            transfers <= '0;
            status <= '0;
            transfer_valid <= '0;
            buffer <= '0;
            buffer_valid <= '0;
            buffer_sent <= '0;
            buffer_held <= '0;
            buffer_lost <= '0;
            buffer_younger <= '0;
            waiting_overlaps <= '0;
            waiting_covers <= '0;
            one_in_memory <= 1'b0;
            two_in_memory <= 1'b0;
            port <= '0;
            queued <= '0;
            port_id <= 1'b0;
            missed <= '0;
            head_shown <= 1'b0;
        end
        else begin
            requests <= requests_next;
            request_valid <= request_valid_next;
            head_shown <= !step_move && (head_shown || head_drives);
            transfers <= transfers_next;
            status <= status_next;
            transfer_valid <= transfer_valid_next;
            buffer <= buffer_next;
            buffer_valid <= buffer_valid_next;
            buffer_sent <= (buffer_sent | buffer_send) & ~freed;
            buffer_held <= port_stores & ~freed;
            buffer_lost <= (buffer_lost | losing) & ~freed;
            if (buffer_insert) begin
                buffer_younger <= buffer_younger_next;
            end
            waiting_overlaps <= waiting_overlaps_next;
            waiting_covers <= waiting_covers_next;
            one_in_memory <= one_stays || push_sends;
            two_in_memory <= two_stay || (one_stays && push_sends);
            port <= port_next;
            queued <= queued_next;
            port_id <= port_id_next;
            missed <= missed_next;
        end
    end

    // A lost store's report waits while the cache reports its own loss. One
    // edge can lose a deferred store and the one on the port.
    // The shown line holds until the cache reports another.
    logic port_loses;
    logic finishing_loses;
    logic report_first; // the reports that wait after this edge, in order
    word_t report_first_line;
    logic report_second;
    word_t report_second_line;

    assign port_loses = port.valid && port.buffered && dcache.access_fault;
    assign finishing_loses = finishing.valid && finishing.buffered && dcache.completion_fault;

    always_comb begin : queue_reports
        report_first = own_report ? lost_behind : lost_pending;
        report_first_line = own_report ? lost_behind_line : lost_line;
        report_second = lost_behind && !own_report;
        report_second_line = lost_behind_line;
        if (finishing_loses) begin
            if (report_first) begin
                report_second = 1'b1;
                report_second_line = finishing.address & LINE_MASK;
            end
            else begin
                report_first = 1'b1;
                report_first_line = finishing.address & LINE_MASK;
            end
        end

        if (port_loses) begin
            if (report_first) begin
                report_second = 1'b1;
                report_second_line = port.address & LINE_MASK;
            end
            else begin
                report_first = 1'b1;
                report_first_line = port.address & LINE_MASK;
            end
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin : lost_store_report
        if (!n_rst) begin
            lost_pending <= 1'b0;
            lost_line <= '0;
            lost_behind <= 1'b0;
            lost_behind_line <= '0;
            shown_lost <= 1'b0;
            shown_line <= '0;
        end
        else begin
            lost_pending <= report_first;
            lost_line <= report_first_line;
            lost_behind <= report_second;
            lost_behind_line <= report_second_line;
            if (own_report) begin
                shown_lost <= 1'b1;
                shown_line <= lost_line;
            end
            else if (dcache.writeback_failed) begin
                shown_lost <= 1'b0;
            end
        end
    end

`ifndef SYNTHESIS
    int recount; // accesses in the memory system

    always_comb begin : recount_memory_accesses
        recount = 0;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            if (transfer_valid[entry] && status[entry].state == TRANSFER_SENT) begin
                recount = recount + 1;
            end
        end
        for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
            if (buffer_sent[slot]) begin
                recount = recount + 1;
            end
        end
    end

    always @(posedge clk) begin
        if (n_rst) begin
            assert (!(commit && discard))
            else begin
                $fatal(1, "lsq: commit and discard together");
            end

            assert (!(commit || discard) || response.valid || (request.valid && immediate.valid))
            else begin
                $fatal(1, "lsq: commit or discard without a response");
            end

            assert (drop <= squashed && (!popped || drop == squashed))
            else begin
                $fatal(1, "lsq: %0d of %0d squashed accesses dropped, response popped %b", drop, squashed, popped);
            end

            assert (request_drop <= squashed && !(request.valid && request_first && drop < request_drop))
            else begin
                $fatal(1, "lsq: a push behind %0d squashed accesses, %0d dropped of %0d", request_drop, drop, squashed);
            end

            assert (!(response.valid && immediate.valid))
            else begin
                $fatal(1, "lsq: response and immediate together");
            end

            assert (!((commit || discard) && request.valid && immediate.valid) || drop == squashed)
            else begin
                $fatal(1, "lsq: immediate taken with %0d of %0d squashed accesses dropped", drop, squashed);
            end

            assert (!(request.valid && request_ready && request.stream != stream))
            else begin
                $fatal(1, "lsq: request pushed from a wrong stream");
            end

            // The registered summaries agree with the queues they summarize.
            assert (one_in_memory == (recount != 0) && two_in_memory == (recount > 1) && recount <= 2)
            else begin
                $fatal(1, "lsq: %0d accesses in memory, registers hold %b%b", recount, two_in_memory,
                    one_in_memory);
            end

            assert ((request_valid & (request_valid + 1'b1)) == '0 &&
                (transfer_valid & (transfer_valid + 1'b1)) == '0 && $onehot0(oldest(buffer_valid, buffer_younger)))
            else begin
                $fatal(1, "lsq: a queue has a gap");
            end

            assert ((freed & ~(buffer_valid & buffer_sent)) == '0)
            else begin
                $fatal(1, "lsq: a store-buffer slot frees without a sent store");
            end

            assert (port_opens || !(queued.valid && (first_send.valid || push_sends)) && !second_send.valid)
            else begin
                $fatal(1, "lsq: a send finds no room behind the port");
            end
        end
    end
`endif
endmodule
`endif // LSQ_SV
