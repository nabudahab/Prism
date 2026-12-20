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
// one request that is placed in the same cycle. Answers leave one per cycle,
// where gem5's commit discards any number of wrong-stream answers in a cycle
// beside the one it commits.
//
// The model sees the cache as gem5 does with a two-cycle hit that returns one
// response per cycle in send order: a cycle's sends are the requests-head
// retry, then the buffered stores, then execute's push; the first completes
// two cycles after its send and the second three. A load sent in G as the
// first send completes in G+2, and a store the buffer sends in S as the first
// send frees its slot in S+2. Each access records at its send whether it was
// second.
//
// One access at a time uses the cache. A load sent in G is probed in G (from
// the address adder when execute pushes it that cycle), enabled in G+1, where
// the hit drives result, and shown on response from G+2, or G+3 as a second
// send. The probe order may differ from gem5's send order: loads take the
// probe before buffered stores, which the cache absorbs whenever the port is
// otherwise free, often before gem5 sends them. When the cache is slower than
// the model (a miss or a busy port), a load completes in the cycle after its
// data and a store frees its slot in the cycle after the cache absorbs it,
// never earlier than gem5.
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
// - Execute takes at most one answer per cycle, from response or immediate,
//   whether it commits or discards it. An access behind n queued wrong-stream
//   answers is therefore answered at least n cycles after the first of them.
// - request_first gives the request's place in execute's commit order: high
//   when it precedes this cycle's commit or discard, so the access is placed
//   against the queues and store buffer as step left them; low when the pop
//   comes first, so the placement sees the pop's effect.
// - immediate tells what would happen if execute pushed the access request
//   presents now: it depends on registers and request's access fields, never
//   on request.valid. It is valid only when both queues were empty at the
//   start of the cycle and that access would be accepted and complete at once:
//   a store with a free buffer slot, a misaligned access, or a covered load
//   when FORWARD_LAT is 0. A pushed access without immediate enters the queues
//   and later completes on response. Both are never valid together; commit or
//   discard pops response, or immediate in a cycle that pushes, and a
//   committed store enters the store buffer.
// - result carries a current-stream load's value at most once, no later than
//   the cycle execute pops the load: in the cycle the cache hits, or from
//   registers while the load waits in the transfers queue. A load popped in
//   the cycle it is placed without a cache access (through immediate, or on
//   response straight from step) drives no result; its value is the record's
//   load_value.
// - idle is gem5's !accessesInFlight(): no device access is in the memory
//   system or waiting to be popped, and step starts none this cycle. It
//   depends only on registers, hold, stream, head_valid and head_tag, so
//   execute can gate an interrupt on it: a device access that starts is
//   always popped before an interrupt is taken.
//
// System side: hold stops loads and device accesses from starting while
// committed stores keep draining; drained means the store buffer is empty and
// no access is enabled. Raise clean or halt only with hold high and drained,
// and hold through clean_done. clean, clean_done, halt, flushed and the
// write-back error report pass through dcache_if.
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
    output logic request_ready,
    output memory_response_t response,
    output memory_response_t immediate,
    input logic commit,
    input logic discard,
    input logic response_commit, // commit decision evaluated with immediate.valid = 0; read when SPLIT_RESPONSE_COMMIT
    input logic response_discard, // discard decision evaluated with immediate.valid = 0; read when SPLIT_RESPONSE_COMMIT
    output result_t result,
    output logic bypass_cache_valid, // cache-hit load delivers on result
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
        // which the cache completes it. A second send that the cache completes in
        // the cycle after its send keeps its place for one more edge (held).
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
        logic probed; // TRANSFER_SENT: the cache has taken its probe
        logic device_sent; // a device access went to memory (gem5 issuedToMemory)
        logic skipped; // wrong stream before any access: no memory effect
        logic fault;
        logic result_due; // covered load whose value has not been on result
        // gem5 sent another access before this one in its send cycle; set
        // only in the cycle after the send.
        logic second_send;
        logic held; // completed by the cache while second_send; complete from the next edge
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

    // The access enabled on the cache, and the entry its completion updates.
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

    // Each slot of the store buffer's ring, moved to the next slot.
    function automatic logic [BUFFER_SLOTS-1:0] rotate(input logic [BUFFER_SLOTS-1:0] slots);
        return (slots << 1) | (slots >> (BUFFER_SLOTS - 1));
    endfunction

    // The oldest slot of slots, a contiguous part of the ring that ends at
    // its youngest store. Only a full ring can have the insertion slot in it,
    // and then that slot is the oldest.
    function automatic logic [BUFFER_SLOTS-1:0] oldest(input logic [BUFFER_SLOTS-1:0] slots,
        input logic [BUFFER_SLOTS-1:0] insertion);
        return slots & (~rotate(slots) | insertion);
    endfunction

    // gem5 canForwardDataToLoad: the youngest buffered store whose bytes
    // intersect the load's decides. Slots in wrapped are younger than the
    // others, and within each group a higher slot is younger.
    function automatic forward_t search_buffer(input logic [BUFFER_SLOTS-1:0] overlaps,
        input logic [BUFFER_SLOTS-1:0] covers, input logic [BUFFER_SLOTS-1:0] wrapped,
        input buffered_store_t [BUFFER_SLOTS-1:0] slots);
        logic [BUFFER_SLOTS-1:0] younger;
        logic [BUFFER_SLOTS-1:0] youngest; // one-hot or zero: the slot whose store decides
        logic [BUFFER_SLOTS-1:0] supplied; // one bit of the word from each slot
        forward_t found;
        for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
            for (int other = 0; other < BUFFER_SLOTS; other++) begin
                if (other > slot) begin
                    younger[other] = wrapped[other] || !wrapped[slot];
                end
                else begin
                    younger[other] = other != slot && wrapped[other] && !wrapped[slot];
                end
            end
            youngest[slot] = overlaps[slot] && (overlaps & younger) == '0;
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

    // The store buffer is a ring of fixed slots. Stores enter at insert_slot,
    // and the slots below it (wrapped) hold stores younger than the others.
    // Stores are sent, absorbed and freed in order, so each of these bits
    // marks the oldest part of the ring. They are zero in an empty slot.
    buffered_store_t [BUFFER_SLOTS-1:0] buffer;
    logic [BUFFER_SLOTS-1:0] buffer_valid;
    // gem5 has sent the store to memory; its slot frees one edge later once
    // the cache has absorbed it.
    logic [BUFFER_SLOTS-1:0] buffer_sent;
    logic [BUFFER_SLOTS-1:0] buffer_absorbed; // the cache completed the write
    logic [BUFFER_SLOTS-1:0] buffer_lost; // the cache completed it with access_fault; it no longer forwards
    // gem5 sent another access before this store in its send cycle; set only
    // in the cycle after the send.
    logic [BUFFER_SLOTS-1:0] buffer_second_send;
    logic [BUFFER_SLOTS-1:0] wrapped;
    // Buffered stores against each requests entry, so the head's search
    // compares no address. overlaps is zero for an empty slot and a lost store.
    logic [REQUESTS-1:0][BUFFER_SLOTS-1:0] waiting_overlaps;
    logic [REQUESTS-1:0][BUFFER_SLOTS-1:0] waiting_covers;

    // gem5 numAccessesInMemorySystem, at most two: the sent transfers entries
    // and the sent stores whose slots are not yet free.
    logic one_in_memory; // at least one
    logic two_in_memory;
    port_t port;
    logic lost_pending; // a buffered store was lost and is not yet reported
    word_t lost_line;
    logic lost_line_shown; // writeback_failed_line shows lost_line, not the cache's line

    // Summaries of the registers at the start of the cycle, after the
    // responses that arrive in it (gem5 applies them before its tick).
    // *_first vectors are one-hot or zero.
    logic store_in_transfers; // gem5 numStoresInTransfers != 0
    logic pending_found; // a sent transfers entry still needs its probe
    logic [TRANSFERS-1:0] pending_first; // the oldest such entry
    logic owed_found; // a covered load still owes its result
    logic [TRANSFERS-1:0] owed_first; // the oldest such load
    logic device_in_memory; // gem5 numAccessesIssuedToMemory != 0
    logic [BUFFER_SLOTS-1:0] insert_slot; // one-hot, the slot the next committed store takes
    logic buffer_room; // gem5 storeBuffer.canInsert()
    logic all_absorbed; // the cache holds every committed store
    logic store_found; // a buffered store still needs its probe
    logic [BUFFER_SLOTS-1:0] store_first; // the oldest such store
    logic [BUFFER_SLOTS-1:0] buffer_unsent; // stores the buffer has not sent
    logic [BUFFER_SLOTS-1:0] unsent_first;
    logic [BUFFER_SLOTS-1:0] unsent_second;

    always_comb begin : summarize_transfers
        logic [TRANSFERS-1:0] stores;
        logic [TRANSFERS-1:0] devices;
        logic [TRANSFERS-1:0] pending;
        logic [TRANSFERS-1:0] owing;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            stores[entry] = transfer_valid[entry] && transfers[entry].store;
            devices[entry] = status[entry].device_sent;
            pending[entry] = status[entry].state == TRANSFER_SENT && !status[entry].probed;
            owing[entry] = status[entry].result_due;
        end
        store_in_transfers = |stores;
        device_in_memory = |devices;
        pending_found = |pending;
        owed_found = |owing;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            pending_first[entry] = pending[entry] && (pending & ~({TRANSFERS{1'b1}} << entry)) == '0;
            owed_first[entry] = owing[entry] && (owing & ~({TRANSFERS{1'b1}} << entry)) == '0;
        end
    end

    // The store enabled on the port is skipped so the next one can be probed
    // behind it.
    always_comb begin : summarize_buffer
        logic [BUFFER_SLOTS-1:0] unabsorbed;
        logic [BUFFER_SLOTS-1:0] unprobed;
        insert_slot = ~wrapped & ((wrapped << 1) | BUFFER_SLOTS'(1));
        buffer_room = !(&buffer_valid);
        buffer_unsent = buffer_valid & ~buffer_sent;
        unsent_first = oldest(buffer_unsent, insert_slot);
        unsent_second = buffer_unsent & rotate(unsent_first) & ~unsent_first;
        unabsorbed = buffer_valid & ~buffer_absorbed;
        unprobed = unabsorbed;
        if (port.valid && port.buffered) begin
            unprobed = unabsorbed & ~port.buffer_slot;
        end
        all_absorbed = unabsorbed == '0;
        store_first = oldest(unprobed, insert_slot);
        store_found = |unprobed;
    end

    logic port_opens; // the port takes a probed access at this edge
    logic port_done; // the enabled access completes at this edge
    logic loads_blocked;
    logic stores_blocked;

    assign port_opens = !port.valid || dcache.hit;
    assign port_done = port.valid && (dcache.hit || dcache.access_fault);
    assign loads_blocked = hold || clean || halt;
    assign stores_blocked = clean || halt || (lost_pending && dcache.writeback_failed);

    // gem5 lsq.step(): retry the requests head, then let the store buffer send.
    access_t head_request;
    forward_t head_forward;
    placement_t step_placement;
    logic head_device_start; // the requests head may start a device access now
    logic step_move;
    logic step_send; // the requests head goes to the cache this cycle
    logic [BUFFER_SLOTS-1:0] buffer_send; // gem5 storeBuffer.step() sends these slots
    logic [BUFFER_SLOTS-1:0] buffer_second; // a buffer_send slot that follows another send of this cycle

    assign head_request = requests[0];
    assign head_forward = search_buffer(waiting_overlaps[0], waiting_covers[0], wrapped, buffer);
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
    // A device access also waits for an idle port, so it never queues
    // behind a speculative load.
    assign head_device_start = (head_tag == head_request.tag && all_absorbed) &&
        (!pending_found && (head_valid && !hold && !port.valid));
    assign step_placement = place(head_request, stream, request_valid[0] && !transfer_valid[TRANSFERS-1],
        store_in_transfers, !two_in_memory, |waiting_overlaps[0], head_covers_fast, head_device_start);
    assign step_move = step_placement.moves;
    assign step_send = step_placement.sends;

    // The memory limit of two also keeps the buffer within gem5's
    // executeLSQMaxStoreBufferStoresPerCycle = 2.
    assign buffer_send = (unsent_first & {BUFFER_SLOTS{!two_in_memory && !(one_in_memory && step_send)}}) |
        (unsent_second & {BUFFER_SLOTS{!one_in_memory && !step_send}});
    assign buffer_second = buffer_send & (unsent_second | {BUFFER_SLOTS{step_send}});

    // The queues as step leaves them, before execute's pop and push. The
    // entry step moves follows the transfers entries, so whichever response
    // execute pops, the queue's head or the entry step moved into an empty
    // queue, is staged entry 0 and the pop is a shift by one.
    logic [TRANSFERS:0] step_slot; // one-hot, the first free transfers entry
    logic [TRANSFERS-1:0] staged_valid;
    logic [TRANSFERS-1:0] staged_stores;
    logic [REQUESTS-1:0] staged_request_valid;
    access_t [REQUESTS-1:0] staged_requests;

    assign step_slot = {transfer_valid, 1'b1} & ~{1'b0, transfer_valid};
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

    // gem5 findResponse, which runs after lsq.step(): the transfers head
    // when complete or a store the buffer can take now, or, with the queue
    // empty, the requests head that step places that way this cycle. An
    // empty transfers queue has room and no store, and an access that
    // completes at once needs no memory slot, so that placement leaves out
    // the rest of step's decision.
    placement_t head_alone; // the requests head placed into an empty transfers queue
    access_t step_access; // the requests head as it enters the transfers queue
    access_t response_access;
    logic response_stores; // the response is a store for the store buffer

    assign head_alone = place(head_request, stream, 1'b1, 1'b0, 1'b0, |waiting_overlaps[0], head_covers_fast,
        1'b0);
    assign step_access = with_bytes(head_request, head_forward.word);
    assign response_access = transfer_valid[0] ? transfers[0] : step_access;

    always_comb begin : response_record
        response = make_response(response_access, transfer_valid[0] ? status[0].skipped : head_alone.skipped,
            transfer_valid[0] ? status[0].fault : head_alone.fault);
        if (transfer_valid[0]) begin
            response.valid = status[0].state == TRANSFER_COMPLETE ||
                (status[0].state == TRANSFER_BUFFERED && buffer_room);
        end
        else begin
            response.valid = request_valid[0] && completes(head_alone, buffer_room);
        end
    end

    assign response_stores = buffer_room && (transfer_valid[0] ? status[0].state == TRANSFER_BUFFERED
        : request_valid[0] && head_alone.stores);

    // The access execute presents. When HAS_OFFSET is 0, execute supplies the
    // resolved byte address directly on request.base without a second adder.
    word_t push_address;
    access_t push_request;
    logic [3:0] push_lanes;
    logic [3:0] response_lanes;
    logic [BUFFER_SLOTS-1:0][BUFFER_SLOTS-1:0] buffer_younger; // [slot][other]: other is younger than slot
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

    always_comb begin : precompute_buffer_age
        for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
            for (int other = 0; other < BUFFER_SLOTS; other++) begin
                if (other > slot) begin
                    buffer_younger[slot][other] = wrapped[other] || !wrapped[slot];
                end
                else begin
                    buffer_younger[slot][other] = other != slot && wrapped[other] && !wrapped[slot];
                end
            end
        end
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

    // immediate needs both queues empty, so the presented access meets no
    // older access but the buffered stores. Keep covers_lut dependent only on
    // registers and push_lanes so push_covers_fast maps to a single MUXF8 slice
    // lookup, then combine with kept imm_without_forward and imm_reads_ram in
    // one LUT3.
    logic queues_empty;
    placement_t push_alone; // the presented access placed into empty queues
    (* keep = "true" *) logic imm_without_forward;
    (* keep = "true" *) logic imm_reads_ram;
    logic push_covers_fast;
    (* max_fanout = 16 *) logic immediate_valid_fast;

    assign queues_empty = !request_valid[0] && !transfer_valid[0];
    // push_alone reads only skipped/fault/performs/stores, which do not depend
    // on push_forward; passing zeros keeps push_overlaps off imm_without_forward.
    assign push_alone = place(push_request, stream, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0);
    assign imm_without_forward = queues_empty &&
        (!push_alone.performs || (push_alone.stores && buffer_room));
    assign imm_reads_ram = (FORWARD_LAT == 0) && queues_empty && push_alone.performs &&
        !push_request.store && !push_request.device;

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
    // gem5's commit loop pops the response before or after the push in the
    // same cycle. When the pop comes first (request_first low), the placement
    // sees it: the space it frees, the store it removes, and, on a commit,
    // that store's entry into the store buffer. When the push comes first, it
    // is placed without the pop. commit, discard, request_first and
    // request.valid arrive late in the cycle, so the placement is evaluated
    // for each order from registers and the presented access, and the late
    // bits only select one.
    push_view_t push_view_plain; // no pop before the push
    push_view_t push_view_committed; // after commit popped the response
    push_view_t push_view_discarded; // after discard popped the response
    push_view_t push_view;
    logic push_memory_slot; // the memory system has room for an access after step's sends
    logic push_second; // a sent push follows a retry or buffered-store send of this cycle
    logic push_port_free; // no older sent load needs the probe this cycle
    logic stores_behind_response;

    assign request_ready = !staged_request_valid[REQUESTS-1];
    assign push_memory_slot = !two_in_memory && !(one_in_memory && (step_send || buffer_unsent != '0)) &&
        !(step_send && buffer_unsent != '0) && unsent_second == '0;
    assign push_second = step_send || buffer_unsent != '0;
    assign push_port_free = !pending_found && !step_send && !loads_blocked;
    assign stores_behind_response = (staged_stores >> 1) != '0;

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
        push_view_plain = view_push(place(push_request, stream, !staged_valid[TRANSFERS-1], staged_stores != '0,
            push_memory_slot, push_forward.overlaps, push_forward.covers, 1'b0), !staged_request_valid[0],
            push_port_free);
        push_view_committed = push_view_plain;
        push_view_discarded = push_view_plain;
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
        push_view = push_view_plain;
        if (!request_first) begin
            if (resp_commit) begin
                push_view = push_view_committed;
            end
            else if (resp_discard) begin
                push_view = push_view_discarded;
            end
        end
    end

    logic popped; // execute pops response: staged transfers entry 0 leaves
    logic push_enters; // the pushed access enters the transfers queue
    logic push_waits; // the pushed access enters the requests queue
    logic push_sends;
    logic immediate_stores; // the presented access is a store that can commit at once
    logic buffer_insert; // a committed store enters the store buffer
    access_t inserted_store;

    assign popped = (resp_commit || resp_discard) && response.valid;
    // An access execute pops through immediate enters no queue.
    assign push_enters = request.valid && push_view.moves && !((commit || discard) && immediate.valid);
    assign push_waits = request.valid && request_ready && !push_view.moves;
    assign push_sends = request.valid && push_view.sends;
    assign immediate_stores = queues_empty && buffer_room && push_alone.stores;
    assign buffer_insert = (resp_commit && response_stores) || (commit && request.valid && immediate_stores);
    assign inserted_store = queues_empty ? push_request : response_access;

    // Probe selection, in priority order: the oldest sent transfers entry
    // still needing its probe; the requests head that step sends; the access
    // execute pushes; the oldest buffered store the cache has not absorbed;
    // the store at the transfers head that execute can commit now. A pushed
    // load takes the probe only when its placement sends it this cycle, so a
    // forwarded or waiting load never keeps a store from the cache. That
    // decision is late, so early_port holds the choice without it, and a
    // pushed load only replaces that choice.
    // A pushed store and the transfers-head store are probed before commit is
    // known: the store is enabled next cycle only if it was committed into
    // the store buffer, and otherwise the probe enables nothing. A store is
    // probed only behind every older buffered store, so stores reach the
    // cache in order, and never while a lost-store report waits to be shown,
    // so the one-entry report cannot be overwritten.
    logic use_pending;
    logic use_step;
    logic use_store; // unless a pushed load takes the probe
    logic use_committing; // the transfers-head store, likewise
    logic use_push_store; // the presented store, if execute pushes it
    (* max_fanout = 16 *) logic use_push_load;
    access_t pending_access;
    buffered_store_t selected_store;
    word_t early_word; // the early choice's store bytes in their lanes
    port_t early_port; // valid: enabled next cycle whatever execute commits
    logic [TRANSFERS:0] early_transfer_slot; // its transfers entry before the pop

    always_comb begin : select_access
        pending_access = '0;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            if (pending_first[entry]) begin
                pending_access = pending_access | transfers[entry];
            end
        end
        selected_store = '0;
        for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
            if (store_first[slot]) begin
                selected_store = selected_store | buffer[slot];
            end
        end
    end

    assign use_pending = pending_found && !loads_blocked;
    assign use_step = !pending_found && step_send && !loads_blocked;
    assign use_store = !(use_pending || use_step) && store_found && !stores_blocked;
    assign use_committing = !(use_pending || use_step) && !store_found && response_stores && !stores_blocked;
    assign use_push_store = queues_empty && push_request.store && !push_request.misaligned && !store_found &&
        !stores_blocked;

    // Factor push_overlaps == '0 out of all three placement views so late
    // push_overlaps enters use_push_load through one final LUT6 before
    // dcache.probe_address enters store_queue overlap comparison.
    logic probe_base;
    logic can_probe_plain;
    logic can_probe_comm;
    logic can_probe_disc;
    logic can_probe_early;

    assign probe_base = !staged_request_valid[0] && push_port_free && push_memory_slot &&
        push_alone.performs && !push_request.store && !push_request.device;
    assign can_probe_plain = probe_base && !staged_valid[TRANSFERS-1] && (staged_stores == '0);
    assign can_probe_disc = response.valid ? (probe_base && !stores_behind_response) : can_probe_plain;
    assign can_probe_comm = response.valid ?
        (probe_base && !stores_behind_response && !committing_overlaps) : can_probe_plain;
    assign can_probe_early = request.valid &&
        (request_first ? can_probe_plain :
            (resp_commit ? can_probe_comm : (resp_discard ? can_probe_disc : can_probe_plain)));
    assign use_push_load = can_probe_early && (push_overlaps == '0);

`ifndef SYNTHESIS
    always @(posedge clk or negedge n_rst) begin
        if (n_rst && use_push_load !== (request.valid && push_view.probes)) begin
            $fatal(1, "lsq: factored use_push_load disagrees with push_view.probes");
        end
    end
`endif

    always_comb begin : choose_early_port
        early_port = '0;
        early_port.valid = use_pending || use_step || use_store;
        early_transfer_slot = use_pending ? {1'b0, pending_first} : step_slot;
        if (use_pending) begin
            early_port.write = pending_access.store;
            early_port.address = pending_access.address;
            early_port.size = pending_access.size;
            early_port.load_unsigned = pending_access.load_unsigned;
            early_word = pending_access.word;
        end
        else if (use_step) begin
            early_port.write = head_request.store;
            early_port.address = head_request.address;
            early_port.size = head_request.size;
            early_port.load_unsigned = head_request.load_unsigned;
            early_word = head_request.word;
        end
        else if (store_found) begin
            early_port.write = 1'b1;
            early_port.buffered = 1'b1;
            early_port.buffer_slot = store_first;
            early_port.address = selected_store.address;
            early_port.size = selected_store.size;
            early_word = selected_store.word;
        end
        else begin
            early_port.write = 1'b1;
            early_port.buffered = 1'b1;
            early_port.buffer_slot = insert_slot;
            early_port.address = inserted_store.address;
            early_port.size = inserted_store.size;
            early_word = inserted_store.word;
        end
        early_port.data = early_word >> (8 * early_port.address[1:0]);
    end

    assign dcache.probe_accept = use_pending || use_step || use_store || use_committing || use_push_load ||
        (use_push_store && request.valid);
    assign dcache.probe_address = use_push_load ? push_address : early_port.address;
    assign dcache.probe_size = use_push_load ? request.size : early_port.size;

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

    // result order: a load at the transfers head that still owes its result
    // (execute may pop it this cycle), then the cache hit, then the oldest
    // load that owes its result. A cache hit that loses the bus completes
    // owing its result, so every load popped through response has had its
    // result by its pop cycle. A head that owes is the oldest that owes.
    access_t port_access; // the transfers entry on the port
    access_t owed_access;
    logic head_result; // the transfers head drives result this cycle
    logic cache_result; // the cache hit drives it
    logic owed_result; // an owed load drives it or is dropped from a wrong stream

    always_comb begin : select_result_entries
        port_access = '0;
        owed_access = '0;
        for (int entry = 0; entry < TRANSFERS; entry++) begin
            if (port.transfer_slot[entry]) begin
                port_access = port_access | transfers[entry];
            end
            if (owed_first[entry]) begin
                owed_access = owed_access | transfers[entry];
            end
        end
    end

    assign head_result = status[0].result_due && transfers[0].stream == stream;
    assign cache_result = port.valid && !port.write && dcache.hit && !head_result;
    assign owed_result = owed_found && !cache_result;

    // Precompute result_value for both values of dcache.hit so late dcache.hit
    // enters result.value through a single final 2:1 mux, and export a 1-LUT
    // bypass_cache_valid alongside registered port_access.tag.
    logic cache_can_bypass;
    (* max_fanout = 16 *) logic bypass_cache_valid_out;
    word_t cache_load_value;
    word_t owed_load_value;
    logic owed_no_cache;
    logic owed_if_miss;
    word_t result_val_if_hit;
    word_t result_val_if_miss;
    (* max_fanout = 16 *) word_t result_value_out;

    assign cache_can_bypass = port.valid && !port.write && !head_result && (port_access.stream == stream);
    assign bypass_cache_valid_out = cache_can_bypass && dcache.hit;
    assign bypass_cache_valid = bypass_cache_valid_out;
    assign bypass_cache_tag = port_access.tag;

    // Direct 1-LUT6 per-bit sign/zero extension from registered port.size and
    // port.load_unsigned avoids a second LUT level on the load-use bypass path.
    (* max_fanout = 16 *) logic cache_sign7;
    (* max_fanout = 16 *) logic cache_sign15;

    assign cache_sign7 = dcache.read_data[7];
    assign cache_sign15 = dcache.read_data[15];

    always_comb begin : extend_cache_load
        logic ext_byte_signed;
        logic ext_half_signed;
        logic is_byte;
        logic is_half;

        is_byte = port.size == ACCESS_BYTE;
        is_half = port.size == ACCESS_HALF;
        ext_byte_signed = !port.load_unsigned && is_byte;
        ext_half_signed = !port.load_unsigned && is_half;
        cache_load_value[7:0] = dcache.read_data[7:0];
        for (int b = 8; b < 16; b++) begin
            cache_load_value[b] = is_byte ? (ext_byte_signed && cache_sign7) : dcache.read_data[b];
        end
        for (int b = 16; b < 32; b++) begin
            cache_load_value[b] = is_byte ? (ext_byte_signed && cache_sign7) :
                (is_half ? (ext_half_signed && cache_sign15) : dcache.read_data[b]);
        end
    end

    assign owed_load_value = load_value(owed_access);
    assign owed_no_cache = head_result || (owed_found && !(port.valid && !port.write));
    assign owed_if_miss = owed_no_cache || owed_found;
    assign result_val_if_hit = owed_no_cache ? owed_load_value : cache_load_value;
    assign result_val_if_miss = owed_if_miss ? owed_load_value : cache_load_value;
    assign result_value_out = dcache.hit ? result_val_if_hit : result_val_if_miss;
    assign bypass_cache_value = cache_load_value;
    assign bypass_owed_value = owed_load_value;
    // Wrong-stream owed transfers hold tags in [head, current_tag) that cannot
    // match any current-stream waiter in int_unit, so owed_found alone keeps
    // stream off the load-use bypass select.
    assign bypass_owed_valid = owed_found;
    assign bypass_owed_tag = owed_access.tag;

    always_comb begin : result_bus
        result = '0;
        if (cache_result) begin
            result.valid = port_access.stream == stream;
            result.tag = port_access.tag;
        end
        else if (owed_found) begin
            result.valid = owed_access.stream == stream;
            result.tag = owed_access.tag;
        end
        result.value = result_value_out;
    end

    logic own_report; // the lost-store report goes out this cycle

    assign own_report = lost_pending && !dcache.writeback_failed;
    assign writeback_failed = dcache.writeback_failed || own_report;
    assign writeback_failed_line = own_report || (lost_line_shown && !dcache.writeback_failed)
        ? lost_line : dcache.writeback_failed_line;

    // step_placement depends only on registers, stream, head_valid, head_tag and
    // hold, never on this cycle's request, commit or discard.
    assign idle = !(device_in_memory || step_placement.sends_device);
    assign drained = buffer_valid == '0 && !port.valid;

    // Next transfers queue. Everything but the selects by commit, discard,
    // request.valid and request_first is evaluated beside them, so each late
    // bit passes only through selects and enables.
    logic [TRANSFERS:0] push_slot; // one-hot, the first free staged entry, before the pop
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
            staged_status[entry].second_send = 1'b0;
            if (status[entry].held) begin
                staged_status[entry].state = TRANSFER_COMPLETE;
                staged_status[entry].held = 1'b0;
            end

            if (use_pending && port_opens && pending_first[entry]) begin
                staged_status[entry].probed = 1'b1;
            end

            if (owed_result && owed_first[entry]) begin
                staged_status[entry].result_due = 1'b0;
            end

            if (port.valid && !port.buffered && port.transfer_slot[entry]) begin
                // The word of a load is read only once the load completes
                // without a fault, so a miss may store any bytes here.
                if (!port.write) begin
                    staged_transfers[entry].word = dcache.read_data << (8 * port.address[1:0]);
                end

                // gem5's cache returns one response per cycle, so a second
                // send that the cache completes in the cycle after its send
                // stays in the memory system for one more cycle.
                if (port_done) begin
                    if (status[entry].second_send) begin
                        staged_status[entry].held = 1'b1;
                    end
                    else begin
                        staged_status[entry].state = TRANSFER_COMPLETE;
                    end
                    staged_status[entry].fault = dcache.access_fault;
                    staged_status[entry].result_due = !port.write && !dcache.access_fault && head_result &&
                        transfers[entry].stream == stream;
                end
            end

            if (step_slot[entry]) begin
                staged_transfers[entry] = step_access;
                if (step_move) begin
                    staged_status[entry].state = placed_state(step_placement.stores, step_placement.sends);
                    staged_status[entry].probed = use_step && port_opens;
                    staged_status[entry].device_sent = step_placement.sends_device;
                    staged_status[entry].skipped = step_placement.skipped;
                    staged_status[entry].fault = step_placement.fault;
                    staged_status[entry].result_due = step_placement.forwards;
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
        push_status.probed = push_view.probes && port_opens;
        push_status.result_due = push_view.forwards;
        push_status.second_send = push_view.sends && push_second;
    end

    always_comb begin : next_transfers
        logic [TRANSFERS-1:0] entry_slot; // push_slot after the pop
        transfers_next = staged_transfers;
        status_next = staged_status;
        transfer_valid_next = staged_valid;
        entry_slot = push_slot[TRANSFERS-1:0];
        if (popped) begin
            for (int entry = 0; entry + 1 < TRANSFERS; entry++) begin
                transfers_next[entry] = staged_transfers[entry+1];
            end
            status_next = staged_status >> $bits(status_t);
            transfer_valid_next = staged_valid >> 1;
            entry_slot = push_slot[TRANSFERS:1];
        end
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

    // A slot frees one edge after gem5 sent its store (the two-cycle write
    // response), or two edges after when the store was the cycle's second
    // send, once the cache holds the store. Under hold an absorbed store
    // frees without its send: loads that hold keeps from the cache may fill
    // both memory slots, and the store would otherwise never be sent. A cycle's
    // second send is its youngest, so freed slots are always the oldest.
    logic [BUFFER_SLOTS-1:0] absorbing; // the cache completes these stores at this edge
    logic [BUFFER_SLOTS-1:0] losing; // with access_fault
    logic [BUFFER_SLOTS-1:0] freed; // slots that free at this edge
    buffered_store_t [BUFFER_SLOTS-1:0] buffer_next;
    logic [BUFFER_SLOTS-1:0] buffer_valid_next;
    logic [BUFFER_SLOTS-1:0] wrapped_next;

    assign absorbing = port.buffer_slot & {BUFFER_SLOTS{port_done && port.buffered}};
    assign losing = absorbing & {BUFFER_SLOTS{dcache.access_fault}};
    assign freed = buffer_valid & ((buffer_sent & ~buffer_second_send) | {BUFFER_SLOTS{hold}}) &
        (buffer_absorbed | absorbing);

    always_comb begin : next_buffer
        buffer_next = buffer;
        buffer_valid_next = buffer_valid & ~freed;
        wrapped_next = wrapped;
        for (int slot = 0; slot < BUFFER_SLOTS; slot++) begin
            if (insert_slot[slot] && !buffer_valid[slot]) begin
                buffer_next[slot] = '{
                    address: inserted_store.address,
                    size: inserted_store.size,
                    lanes: byte_lanes(inserted_store.address[1:0], inserted_store.size),
                    word: inserted_store.word
                };
            end
        end
        if (buffer_insert) begin
            buffer_valid_next = (buffer_valid & ~freed) | insert_slot;
            wrapped_next = insert_slot[BUFFER_SLOTS-1] ? '0 : wrapped | insert_slot;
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

    // transfer_slot in port_next addresses the queue after the pop.
    port_t port_next;

    always_comb begin : next_port
        logic [TRANSFERS:0] transfer_slot; // before the pop
        if (port_opens) begin
            port_next = early_port;
            port_next.valid = early_port.valid || use_push_load ||
                (commit && (use_committing || (use_push_store && request.valid && immediate_stores)));
            transfer_slot = early_transfer_slot;
            if (use_push_load) begin
                port_next.write = 1'b0;
                port_next.buffered = 1'b0;
                port_next.address = push_address;
                port_next.size = request.size;
                port_next.load_unsigned = request.load_unsigned;
                transfer_slot = push_slot;
            end
        end
        else begin
            port_next = port;
            port_next.valid = !dcache.access_fault;
            transfer_slot = {1'b0, port.transfer_slot};
        end
        port_next.transfer_slot = popped ? transfer_slot[TRANSFERS:1] : transfer_slot[TRANSFERS-1:0];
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
            buffer_absorbed <= '0;
            buffer_lost <= '0;
            buffer_second_send <= '0;
            wrapped <= '0;
            waiting_overlaps <= '0;
            waiting_covers <= '0;
            one_in_memory <= 1'b0;
            two_in_memory <= 1'b0;
            port <= '0;
        end
        else begin
            requests <= requests_next;
            request_valid <= request_valid_next;
            transfers <= transfers_next;
            status <= status_next;
            transfer_valid <= transfer_valid_next;
            buffer <= buffer_next;
            buffer_valid <= buffer_valid_next;
            buffer_sent <= (buffer_sent | buffer_send) & ~freed;
            buffer_absorbed <= (buffer_absorbed | absorbing) & ~freed;
            buffer_lost <= (buffer_lost | losing) & ~freed;
            buffer_second_send <= buffer_second & ~freed;
            wrapped <= wrapped_next;
            waiting_overlaps <= waiting_overlaps_next;
            waiting_covers <= waiting_covers_next;
            one_in_memory <= one_stays || push_sends;
            two_in_memory <= two_stay || (one_stays && push_sends);
            port <= port_next;
        end
    end

    // A lost store's report waits while the cache reports its own loss.
    // The shown line holds until the cache reports another.
    always_ff @(posedge clk or negedge n_rst) begin : lost_store_report
        if (!n_rst) begin
            lost_pending <= 1'b0;
            lost_line <= '0;
            lost_line_shown <= 1'b0;
        end
        else begin
            if (losing != '0) begin
                lost_pending <= 1'b1;
                lost_line <= port.address & LINE_MASK;
            end
            else if (own_report) begin
                lost_pending <= 1'b0;
            end

            if (own_report) begin
                lost_line_shown <= 1'b1;
            end
            else if (dcache.writeback_failed) begin
                lost_line_shown <= 1'b0;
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

            assert (!(response.valid && immediate.valid))
            else begin
                $fatal(1, "lsq: response and immediate together");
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
                (transfer_valid & (transfer_valid + 1'b1)) == '0 && $onehot0(oldest(buffer_valid, insert_slot)))
            else begin
                $fatal(1, "lsq: a queue has a gap");
            end

            assert ((freed & ~(oldest(buffer_valid, insert_slot) | rotate(freed))) == '0)
            else begin
                $fatal(1, "lsq: a store-buffer slot frees before an older one");
            end
        end
    end
`endif
endmodule
`endif // LSQ_SV
