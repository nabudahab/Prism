`ifndef DCACHE
`define DCACHE

`include "riscv_pkg.vh"
`include "memory_map_pkg.vh"
`include "memory_bus_pkg.vh"
`include "dcache_uarch_pkg.vh"
`include "cache_replacement_pkg.vh"
`include "coherence_pkg.vh"
`include "coherent_bus_if.vh"
`include "cache_fabric_if.vh"
`include "dcache_if.vh"

// Blocking write-back cache with 2**DIDX_W sets of DWAYS lines of DLINE_BYTES
// bytes. One outstanding line transaction uses cache_fabric_if.vh and
// coherent_bus_if.vh. Tie the coherence inputs to zero for a private cache.
// Hart requests and probes follow dcache_if.vh. Asynchronous active-low n_rst
// discards resident lines and queued stores.
// EX probes initiate synchronous tag and data reads in every way. MEM keeps
// the snapshot while background reads reuse the port. Each BRAM row packs a
// tag beside each word of its beat. All victim beats are saved before a
// write-back starts, so the requester can present consecutive beats.
// COHERENCE_PROTOCOL selects MSI or MESI line states. Loads use any resident
// line; stores modify only an EXCLUSIVE or MODIFIED line. The cache registers
// each snoop command before looking it up and answers from registers. A
// snooped resident line is read through the BRAM read port into snoop_line
// before the answer leaves SNOOP_PENDING.
// STORE_QUEUE_SIZE (default dcache_uarch_pkg::STORE_QUEUE_SIZE) entries of
// store_queue.sv hold completed stores. A cacheable store completes only
// while the queue has space: it writes its owned resident line, or completes
// into the queue on a miss, a SHARED line or an overlap with a queued store.
// The queue drains in order while no hart access is served: an owned line
// merges the head, a SHARED line first acquires ownership with an upgrade,
// and a missing line refills exclusively with the head merged.
// Loads forward from the youngest overlapping entry when it covers them and
// otherwise wait for drains. Uncached accesses, clean and halt wait for an
// empty queue. A store that would enter the queue but whose line is outside
// installed RAM completes with access_fault instead. A drain whose refill
// fails reports its line through writeback_failed. With 0, the queue and its
// logic are absent: a store miss refills exclusively and a store to a SHARED
// line upgrades before completing.
module dcache #(
    parameter int STORE_QUEUE_SIZE = dcache_uarch_pkg::STORE_QUEUE_SIZE,
    parameter coherence_pkg::coherence_protocol_t COHERENCE_PROTOCOL = dcache_uarch_pkg::COHERENCE_PROTOCOL
) (
    input logic clk,
    input logic n_rst,
    dcache_if.cache dcache,
    cache_fabric_if.dcache cache_bus,
    coherent_bus_if.cache coherence
);
    import riscv_pkg::*;
    import dcache_uarch_pkg::*;
    import core_memory_pkg::*;
    import memory_bus_pkg::*;
    import coherence_pkg::*;
    import cache_replacement_pkg::*;

    // MSI clean lines are SHARED; a depth-zero store's grant marks them MODIFIED.
    localparam cache_state_t CLEAN_STATE = COHERENCE_PROTOCOL == MESI ? EXCLUSIVE : SHARED;
    localparam cache_state_t OWNED_STATE = COHERENCE_PROTOCOL == MESI ? EXCLUSIVE : MODIFIED;

    if (DIDX_W < 1 || DTAG_W < 1) begin : invalid_geometry
        $error("D-cache DIDX_W=%0d with %0d-byte lines must leave a tag bit", DIDX_W, DLINE_BYTES);
    end

    if (DWAYS < 1 || DWAYS > MAX_WAYS || (DWAYS & (DWAYS - 1)) != 0) begin : invalid_ways
        $error("D-cache DWAYS=%0d must be a power of two up to %0d", DWAYS, MAX_WAYS);
    end

    if (!(DLINE_BYTES inside {8, 16, 32, 64}) || DLINE_BYTES != coherence_pkg::LINE_BYTES) begin : line_size
        $error("D-cache needs 8, 16, 32 or 64-byte lines matching the coherent bus");
    end

    if ((memory_map_pkg::RAM_BASE % DLINE_BYTES) != 0) begin : unaligned_base
        $error("%s: ram_base=%0d: must be a multiple of the %0d-byte D-cache line",
            `PRISM_MEMORY_MAP_SOURCE, memory_map_pkg::RAM_BASE, DLINE_BYTES);
    end

    if ((`PRISM_RAM_BYTES % DLINE_BYTES) != 0) begin : partial_line
        $error("%s: ram_bytes=%0d: must be a multiple of the %0d-byte D-cache line",
            `PRISM_MEMORY_MAP_SOURCE, `PRISM_RAM_BYTES, DLINE_BYTES);
    end

    // State and a flip-flop copy of the packed BRAM tag. Snoops compare the
    // copy, so they never compete with EX probes for the tag read.
    typedef struct packed {
        cache_state_t state;
        logic [DTAG_W-1:0] tag; // Meaningful while state != INVALID.
    } cache_metadata_frame_t;
    typedef struct packed {
        cache_metadata_frame_t [DWAYS-1:0] frames;
    } cache_metadata_set_t;
    cache_metadata_set_t [NUM_SETS-1:0] metadata;
    // Combinational reads of a variable way go through one of these sets.
    // Vivado 2025.2's Xsim keeps the old value of metadata[set].frames[way]
    // when only the way changes.
    cache_metadata_set_t demand_set; // MEM's set
    cache_metadata_set_t drain_set; // the queue head's set
    cache_metadata_set_t writeback_set; // the set of the line being written back

    localparam int DATA_INDEX_W = DIDX_W + $clog2(LINE_BEATS); // Set and beat within the line.
    localparam line_beat_t LAST_BEAT = line_beat_t'(LINE_BEATS - 1);
    localparam dcache_state_t FIRST_FILL = LINE_BEATS == 1 ? DCACHE_FILL_HIGH : DCACHE_FILL_LOW;
    localparam dcache_state_t FIRST_WB = LINE_BEATS == 1 ? DCACHE_WB_HIGH : DCACHE_WB_LOW;
    typedef logic [DATA_INDEX_W-1:0] data_index_t;

    function automatic data_index_t row_index(input logic [DIDX_W-1:0] set_index, input line_beat_t beat);
        return (data_index_t'(set_index) << $clog2(LINE_BEATS)) | data_index_t'(beat);
    endfunction

    function automatic line_beat_t word_beat(input logic [DBLK_W-1:0] word_offset);
        return line_beat_t'(word_offset >> 1);
    endfunction

    // Only one way can hold a given tag in a set.
    function automatic way_t matching_way(input logic [DWAYS-1:0] matched);
        way_t selected;
        selected = '0;
        for (int way = 0; way < DWAYS; way++) begin
            selected |= {WAY_W{matched[way]}} & way_t'(way);
        end
        return selected;
    endfunction

    function automatic cache_beat_address_t beat_address(input logic [DTAG_W-1:0] tag,
        input logic [DIDX_W-1:0] set_index, input line_beat_t beat);
        return (cache_beat_address_t'({tag, set_index}) << $clog2(LINE_BEATS)) | cache_beat_address_t'(beat);
    endfunction
    data_index_t probe_data_index;
    data_index_t service_index;
    data_index_t service_index_r;
    data_index_t bank_read_index;
    logic probe_taken; // The probe prepares MEM's next access this edge (dcache_if.vh).
    data_index_t bank_write_index;
    logic service_valid;
    logic read_was_probe;
    word_t [DWAYS-1:0][1:0] bank_words;
    logic [DWAYS-1:0][1:0][DTAG_W-1:0] bank_tags;
    word_t saved_probe_word;
    logic [DWAYS-1:0] saved_probe_match; // Held snapshot's tag equals the MEM tag, after write-event corrections.
    logic [DTAG_W-1:0] bank_write_tag;
    logic service_write_matches;
    word_t [LINE_BEATS-1:0][1:0] victim_words; // Saved write-back data in ascending beat order.
    logic [LINE_BEATS-1:0] victim_held; // victim_words beat belongs to the pending write-back.
    logic [LINE_BEATS-1:0] victim_arriving; // The read port presents that beat of the pending victim this cycle.
    logic victim_ready; // The first beat is saved and the other beats are saved or arriving.
    word_t [DWAYS-1:0][1:0] service_words;
    logic [DWAYS-1:0][1:0] data_write_enable;
    logic tag_event_matches;
    logic head_tags_ready;
    word_t [DWAYS-1:0][1:0] data_write_words; // Per way and bank; only enabled banks use theirs.
    logic head_data_ready;
    logic flush_writeback_ready; // The read port presents the low row of the scanned set.
    logic miss_writeback_ready; // The read port presents the first row of the starting miss's set.
    logic start_dirty; // The replacement way of the starting line is MODIFIED.
    logic start_demand; // A line operation starting this edge is MEM's demand miss, not a drain.
    way_t demand_victim_way; // Replacement way of MEM's set.
    way_t drain_victim_way; // Replacement way of the queue head's set.
    logic demand_dirty; // demand_victim_way of MEM's set is MODIFIED.
    logic drain_dirty; // drain_victim_way of the head's set is MODIFIED.
    logic demand_writeback_ready; // The read port presents the low row of MEM's set.
    logic drain_writeback_ready; // The read port presents the low row of the head's set.
    line_beat_t head_service_beat; // The head's word row, or the second victim row after reading row zero.
    word_t held_probe_address;
    daddr_t held_probe_addr;
    daddr_t store_addr;
    logic write_event_valid; // The preceding edge updates a word or refill beat.
    logic write_event_refill;
    logic write_event_last; // A final refill event supplies the entire line.
    line_beat_t write_event_beat;
    way_t write_event_way;
    daddr_t write_event_addr;
    logic write_event_tag_hit; // write_event_addr.tag equals the tag of the access resident after the event edge.
    word_t [1:0] write_event_words;
    logic forward_write;
    word_t forward_write_word;
    word_t [LINE_BEATS-1:0][1:0] refill_words; // Earlier beats bypass the held probe when the line installs.
    // Controller phase; HIGH names the final refill or write-back beat. The
    // declared encoding keeps the capture select below at the last gate.
    (* fsm_encoding = "none" *) dcache_state_t state;
    dcache_state_t next_state;
    (* keep = "true" *) dcache_state_t state_without_capture; // next_state unless a line operation starts.
    dcache_state_t miss_start_state; // First state of a line operation that starts this edge.
    daddr_t addr;
    daddr_t probe_addr;
    daddr_t miss_addr; // Captured miss address, retained through victim writeback and refill.
    way_t victim_way; // Replacement way; loads on IDLE edges and holds through the line operation.
    way_t next_victim_way;
    logic flushing; // Writebacks belong to the maintenance scan instead of a demand miss.
    logic next_flushing;
    logic [DIDX_W-1:0] flush_idx; // Set under maintenance; all MODIFIED ways drain before advancing.
    logic [DIDX_W-1:0] next_flush_idx;
    way_t flush_way; // Way selected for the current maintenance writeback.
    way_t next_flush_way;
    logic next_flushed;
    logic next_clean_done;
    logic [DWAYS-1:0] hit; // MEM access can use the way: resident for a load, EXCLUSIVE or MODIFIED for a store.
    logic [DWAYS-1:0] resident; // MEM line is resident in the way in any valid state.
    logic active;
    way_t hit_way;
    logic beat_high; // Current refill or write-back beat is the last.
    line_beat_t transfer_beat;
    line_beat_t next_transfer_beat;
    dcache_state_t next_fill_phase;
    dcache_state_t next_wb_phase;
    logic is_fill;
    logic is_writeback;
    logic [DIDX_W-1:0] wb_set; // Selects the scan set or the captured miss set for writeback.
    way_t wb_way; // Selects the scan way or demand-miss victim for writeback.
    word_t selected_word; // Held word of the resident way.
    word_t miss_write_data; // Original low-packed store payload used by write allocation.
    access_size_t miss_size;
    logic miss_write; // Marks a store miss; the line refills exclusively and installs MODIFIED.
    logic demand_candidate; // The MEM access owns a possible demand refill.
    logic capture_flush; // A MODIFIED scan victim starts its write-back preparation.
    logic cache_error; // One-cycle refill error pulse for the held MEM access.
    logic failed_fill; // A refill beat completes with an error.
    logic failed_writeback; // A write-back beat completes with an error.
    logic uncached; // Address falls outside the cacheable regions in memory_map_pkg.
    logic io_pending; // One registered uncached beat is awaiting fabric completion.
    logic io_complete; // One-cycle hart completion after the uncached response is captured.
    logic io_error; // The captured uncached response was an error.
    logic capture_io;
    logic accept_io;

    // Store queue (STORE_QUEUE_SIZE > 0). Without a queue these tie off to an
    // empty queue and every term gated by QUEUED folds away.
    localparam bit QUEUED = STORE_QUEUE_SIZE > 0;
    logic queue_empty;
    logic queue_full;
    logic queue_overlap; // A queued store writes a byte of the MEM access.
    logic queue_covered; // The youngest overlapping store writes every byte of the MEM access.
    word_t queue_forward_word; // That store's bytes in their lanes of the aligned word.
    daddr_t head_addr; // Oldest queued store, the next to drain.
    access_size_t head_size;
    word_t head_data;
    logic queue_push;
    logic queue_pop;
    logic store_can_queue;
    logic queue_store; // MEM store completes into the queue instead of the cache.
    logic line_absent; // MEM line is outside installed RAM.
    logic absent_store; // MEM store would enter the queue but its line is outside installed RAM: it faults.
    logic forward_load; // MEM load completes with queue data.
    logic cache_access; // MEM completion uses the matching synchronous snapshot.
    logic draining; // The miss in progress belongs to the queue head, not to MEM.
    logic drain_request; // Cache is idle and no hart access can use it this cycle.
    logic [DWAYS-1:0] head_hit; // Head store's line is resident and owned, one bit per way.
    logic [DWAYS-1:0] head_tag_match; // Service-read BRAM tag equals the head tag; meaningful with head_decides.
    logic [DWAYS-1:0] head_decides; // Owned way whose head hit is the raw service comparison.
    logic [DWAYS-1:0] head_hit_without_service; // Owned way hit through a write event.
    logic [DWAYS-1:0] head_resident; // Head store's line is resident in any valid state.
    logic [DWAYS-1:0] head_resident_decides; // Valid way whose residency is the raw service comparison.
    logic [DWAYS-1:0] head_resident_without_service; // Valid way resident through a write event.
    logic drain_hit; // Merge the head into its resident line and pop it this edge.
    logic mem_store_candidate; // MEM store would merge if its line is resident.
    logic drain_store_candidate; // Head store would merge if its line is resident.
    logic capture_drain; // Start a write-allocate miss for the head.
    logic drain_done; // The head's refill completes or fails this edge.
    logic capture_line; // A demand or drain miss captures its line this edge.
    daddr_t start_addr; // Address of the miss that starts this edge.
    logic capture_upgrade; // IDLE starts ownership acquisition for a resident SHARED line.
    logic head_store; // The store port serves the queue head: a drain merge or an upgrade.
    logic upgrade_issued; // The registered request carries COHERENT_UPGRADE.
    logic upgrade_grant; // The bus grants ownership this edge; only the request bank uses it.
    logic upgrade_complete; // Ownership was granted on the preceding edge; the line is acquired this edge.
    logic upgrade_merge; // Queue head merges on the rising edge after the upgrade grant.
    way_t upgrade_way; // Resident way of the line being upgraded; loads on IDLE edges.

    if (QUEUED) begin : queue
        store_queue #(.SIZE(STORE_QUEUE_SIZE)) pending_stores (
            .clk(clk),
            .n_rst(n_rst),
            .push(queue_push),
            .push_address(dcache.address),
            .push_size(dcache.size),
            .push_data(dcache.write_data),
            .pop(queue_pop),
            .empty(queue_empty),
            .full(queue_full),
            .head_address(head_addr),
            .head_size(head_size),
            .head_data(head_data),
            .lookup_capture(probe_taken),
            .lookup_address(dcache.probe_address),
            .lookup_size(dcache.probe_size),
            .overlap(queue_overlap),
            .covered(queue_covered),
            .forward_word(queue_forward_word)
        );
    end
    else begin : no_queue
        assign queue_empty = 1'b1;
        assign queue_full = 1'b0;
        assign queue_overlap = 1'b0;
        assign queue_covered = 1'b0;
        assign queue_forward_word = '0;
        assign head_addr = '0;
        assign head_size = ACCESS_WORD;
        assign head_data = '0;
    end

    // The complete outbound beat is the cache-to-fabric implementation timing boundary.
    // Preserve this bank so synthesis cannot fold fields back into cache/FSM
    // selectors. Only these Q outputs (or constants) may drive the data bus.
    typedef struct packed {
        logic read;
        logic write;
        coherent_request_t request;
        cache_beat_address_t address;
        beat_t write_data;
        byte_mask_t mask;
    } data_request_t;
    (* DONT_TOUCH = "true" *) data_request_t memory_request_r;
    data_request_t memory_request_n;

    // Address classes of the resident access come from its probe, which
    // dcache_if.vh requires to carry the same address, so MEM decisions
    // start from registers. Installed RAM is line-aligned, so checking a
    // line's first byte excludes stores that would otherwise complete into a
    // queue before a bus fault.
    word_t probe_line_offset;
    logic held_uncached;
    logic held_line_absent;
    assign probe_line_offset = (dcache.probe_address & ~word_t'(DLINE_BYTES - 1)) - memory_map_pkg::RAM_BASE;

    always_ff @(posedge clk or negedge n_rst) begin : probe_address_classes
        if (!n_rst) begin
            held_uncached <= 1'b0;
            held_line_absent <= 1'b0;
        end
        else if (probe_taken) begin
            held_uncached <= !memory_map_pkg::is_cacheable(dcache.probe_address);
            held_line_absent <= QUEUED && probe_line_offset >= word_t'(`PRISM_RAM_BYTES);
        end
    end
    assign line_absent = held_line_absent;

    // Snoops arrive only while another requester's transaction holds the bus,
    // never between the beats of this cache's own transaction. The command
    // and address are registered first, so the lookup, the metadata update and
    // the hart-side suppression below all start from local flip-flops.
    // A lookup command is handled on its first registered edge and then only
    // answered, however long the bus holds it. The bus separates commands with
    // a SNOOP_NONE cycle, so a registered lookup command always belongs to the
    // transaction the bus is snooping now.
    snoop_command_t snoop_command_r;
    word_t snoop_address_r; // Any byte of the snooped line; held by the bus through the lookup.
    daddr_t snoop_addr;
    logic [DWAYS-1:0] snoop_hit; // One bit per way; resident tags are unique within a set.
    logic snoop_request; // The registered command asks for a lookup.
    logic snoop_answered; // The current lookup command was looked up on an earlier edge.
    logic snoop_lookup; // This edge looks the line up and applies the command.
    logic snoop_write_failed; // The line this cache supplied did not reach memory.
    logic snoop_event; // A lookup or failure notice changes line state this edge.
    logic snoop_share; // A resident line becomes SHARED this edge.
    logic snoop_drop; // A resident line becomes INVALID this edge.
    logic snoop_supply; // The lookup hits a resident line, which the bus may take as its source.
    logic snoop_abort; // A request that has completed no beat is withdrawn this edge.
    way_t snoop_way; // Way of the supplied line; loads on the lookup edge.
    snoop_response_t snoop_report; // Answer held while the bus holds the command.
    logic supply_more; // At least one beat still needs a read-port slot.
    way_t snoop_hit_way;
    logic supply_returning; // The read port presents a beat of the snooped line.
    logic supply_pending; // snoop_line is incomplete; the answer stays SNOOP_PENDING.
    line_beat_t supply_next_beat;
    line_beat_t supply_return_beat;
    line_beat_t snoop_read_beat;
    logic snoop_read; // The snoop wants the read port this cycle.
    logic snoop_read_issue; // The read port serves the snoop at this edge.
    logic snoop_busy; // Hart completions wait: a lookup edge, or supply reads still need the port.

    // snoop_lookup is registered directly so that hart completions gate on a
    // flip-flop: a lookup command arriving after a cycle without one.
    always_ff @(posedge clk or negedge n_rst) begin : snoop_command_registers
        if (!n_rst) begin
            snoop_command_r <= SNOOP_NONE;
            snoop_address_r <= '0;
            snoop_lookup <= 1'b0;
        end
        else begin
            snoop_command_r <= coherence.snoop_command;
            snoop_address_r <= coherence.snoop_address;
            snoop_lookup <= (coherence.snoop_command == SNOOP_READ || coherence.snoop_command == SNOOP_INVALIDATE) &&
                !snoop_request;
        end
    end

    assign snoop_addr = daddr_t'(snoop_address_r);
    for (genvar way = 0; way < DWAYS; way++) begin : snoop_lookup_ways
        assign snoop_hit[way] = metadata[snoop_addr.idx].frames[way].state != INVALID &&
            metadata[snoop_addr.idx].frames[way].tag == snoop_addr.tag;
    end
    assign snoop_hit_way = matching_way(snoop_hit);
    assign snoop_request = snoop_command_r == SNOOP_READ || snoop_command_r == SNOOP_INVALIDATE;
    assign snoop_write_failed = snoop_command_r == SNOOP_WRITE_FAILED;
    assign snoop_event = snoop_lookup || snoop_write_failed;
    assign snoop_share = snoop_lookup && snoop_command_r == SNOOP_READ && (|snoop_hit);
    assign snoop_supply = snoop_lookup && (|snoop_hit);

    // After SNOOP_READ the supplied line stays resident as SHARED; a failed
    // memory write leaves no current copy anywhere else, so it is dropped.
    assign snoop_drop = (|snoop_hit) &&
        ((snoop_lookup && snoop_command_r == SNOOP_INVALIDATE) || snoop_write_failed);

    // A snoop can withdraw an operation that has yet to complete its first
    // beat. Restart from the updated metadata after handling the snoop.
    assign snoop_abort = snoop_event && (|snoop_hit) &&
        (state == DCACHE_WB_READ || state == DCACHE_UPGRADE ||
            ((is_writeback || is_fill) && transfer_beat == '0));

    // EX probes keep read-port priority. Hart completions wait while supply
    // reads need the port, and the snoop state change on the lookup edge
    // prevents any local store from changing the words still to be read.
    assign snoop_read = snoop_supply || supply_more;
    assign snoop_read_beat = snoop_lookup ? '0 : supply_next_beat;
    assign snoop_read_issue = snoop_read && !probe_taken;
    assign supply_pending = supply_more || supply_returning;
    assign snoop_busy = snoop_event || supply_more;

    always_ff @(posedge clk or negedge n_rst) begin : snoop_registers
        if (!n_rst) begin
            snoop_answered <= 1'b0;
            snoop_report <= SNOOP_MISS;
            snoop_way <= '0;
            supply_more <= 1'b0;
            supply_returning <= 1'b0;
            supply_next_beat <= '0;
            supply_return_beat <= '0;
            coherence.snoop_line <= '0;
        end
        else begin
            snoop_answered <= snoop_request;
            if (snoop_lookup) begin
                snoop_way <= snoop_hit_way;
                supply_more <= snoop_supply;
                supply_next_beat <= '0;
                if (!(|snoop_hit)) begin
                    snoop_report <= SNOOP_MISS;
                end
                else if (metadata[snoop_addr.idx].frames[snoop_hit_way].state == MODIFIED) begin
                    snoop_report <= SNOOP_DIRTY;
                end
                else begin
                    snoop_report <= SNOOP_CLEAN;
                end
            end
            supply_returning <= snoop_read_issue;
            if (snoop_read_issue) begin
                supply_more <= snoop_read_beat != LAST_BEAT;
                supply_next_beat <= snoop_read_beat + 1'b1;
                supply_return_beat <= snoop_read_beat;
            end
            if (supply_returning) begin
                coherence.snoop_line[supply_return_beat] <= bank_words[snoop_way];
            end
        end
    end

    // A stale answer from the previous command clears with the SNOOP_NONE
    // cycle that separates commands.
    assign coherence.snoop_response = snoop_answered && snoop_request && !supply_pending
        ? snoop_report : SNOOP_PENDING;

    // The registered lookup command tells the hart which line another
    // requester may be about to write (dcache_if.vh).
    assign dcache.snooped = snoop_request;
    assign dcache.deferred = 1'b0;
    assign dcache.completion = 1'b0;
    assign dcache.completion_id = 1'b0;
    assign dcache.completion_fault = 1'b0;
    assign dcache.completion_data = '0;
    assign dcache.next_hit = 1'b0;
    assign dcache.next_deferred = 1'b0;
    assign dcache.next_read_data = '0;
    assign dcache.snooped_address = snoop_address_r;

    // Line lock (dcache_if.vh, coherent_bus_if.vh). A lock starts only with
    // an empty store queue and after a cycle with no lock, so the bus sees
    // lock fall between two locks and a holder never waits for another
    // holder's line. A locked store that completes into the queue is the
    // queue's only entry, because the queue was empty and the hart's MEM
    // stage holds the atomic. lock_wait rises again once the locked write has
    // reached the line: on the next edge for a direct merge, or after its
    // queue entry drains. The lock then ends, as it does when the hart drops lock.
    logic lock_active; // coherence.lock
    logic lock_granted; // The bus holds the line for this lock.
    logic locked_written; // This lock's write has completed to the hart.
    logic locked_store_queued; // That write waits in the queue; cleared by its drain.
    logic locked_write_done; // A locked write completes on this edge.
    logic lock_ending; // The lock ends on this edge.
    word_t lock_address_r;
    assign locked_write_done = dcache.lock && dcache.write_enable && dcache.hit;
    assign lock_ending = lock_active && !locked_store_queued && (!dcache.lock || locked_written);

    always_ff @(posedge clk or negedge n_rst) begin : line_lock
        if (!n_rst) begin
            lock_active <= 1'b0;
            lock_granted <= 1'b0;
            locked_written <= 1'b0;
            locked_store_queued <= 1'b0;
            lock_address_r <= '0;
        end
        else begin
            if (!lock_active) begin
                if (dcache.lock && queue_empty) begin
                    lock_active <= 1'b1;
                    lock_address_r <= dcache.address;
                end
            end
            else if (lock_ending) begin
                lock_active <= 1'b0;
            end
            lock_granted <= lock_active && !lock_ending && !coherence.lock_wait;

            if (!lock_active || lock_ending) begin
                locked_written <= 1'b0;
            end
            else if (locked_write_done) begin
                locked_written <= 1'b1;
            end

            if (locked_write_done && queue_push) begin
                locked_store_queued <= 1'b1;
            end
            else if (queue_pop) begin
                locked_store_queued <= 1'b0;
            end
        end
    end
    assign coherence.lock = lock_active;
    assign coherence.lock_address = lock_address_r;
    assign dcache.lock_wait = !lock_granted || (locked_written && !locked_store_queued);

    // With a queue, demand refills serve only loads: stores complete into the
    // queue, and a load that overlaps the queue forwards or waits for drains.
    assign demand_candidate = !dcache.halt && !dcache.clean && active && !uncached &&
        !(QUEUED && (dcache.write_enable || queue_overlap));

    // The miss context is meaningful from capture_line until the line
    // operation returns to IDLE. It loads on every IDLE edge from the access
    // that would start, so the late capture decision only selects next_state.
    always_ff @(posedge clk or negedge n_rst) begin : miss_context
        if (!n_rst) begin
            miss_addr <= '0;
            miss_write_data <= '0;
            miss_size <= ACCESS_WORD;
            miss_write <= 0;
        end
        else if (state == DCACHE_IDLE) begin
            if (!QUEUED || demand_candidate) begin
                miss_addr <= addr;
                miss_write_data <= dcache.write_data;
                miss_size <= dcache.size;
                miss_write <= dcache.write_enable;
            end
            else begin
                miss_addr <= head_addr;
                miss_write_data <= head_data;
                miss_size <= head_size;
                miss_write <= 1'b1;
            end
        end
    end
    logic flush_pending; // The scanned set still holds a MODIFIED way.
    logic [DWAYS-1:0] flush_modified;
    way_t flush_candidate;
    for (genvar way = 0; way < DWAYS; way++) begin : flush_candidates
        assign flush_modified[way] = metadata[flush_idx].frames[way].state == MODIFIED;
    end
    assign flush_pending = |flush_modified;
    always_comb begin
        flush_candidate = '0;
        for (int way = DWAYS - 1; way >= 0; way--) begin
            if (flush_modified[way]) begin
                flush_candidate = way_t'(way);
            end
        end
    end
    assign capture_flush = state == DCACHE_FLUSH && !snoop_event && flush_pending;
    // UPGRADE issues its request on its first edge, after the late capture
    // decision has chosen the state. That request stays until the grant or a
    // snoop withdraws it. The grant clears the request at once; the line
    // changes on the following edge, which keeps the bus's grant timing out of
    // the queue and storage enables. The bus leaves an idle cycle after the
    // grant and this cache registers snoops, so no snoop arrives in between.
    assign upgrade_issued = memory_request_r.request == COHERENT_UPGRADE;
    assign upgrade_grant = state == DCACHE_UPGRADE && upgrade_issued && !coherence.upgrade_wait;

    always_ff @(posedge clk or negedge n_rst) begin : upgrade_grant_register
        if (!n_rst) begin
            upgrade_complete <= 1'b0;
        end
        else begin
            upgrade_complete <= upgrade_grant;
        end
    end

    logic upgrade_issue; // UPGRADE presents its request this edge.
    assign upgrade_issue = state == DCACHE_UPGRADE && !upgrade_issued && !upgrade_complete;
    logic request_update_without_capture; // Outbound bank update at launch or beat completion, except capture_line.
    assign request_update_without_capture =
        (state == DCACHE_WB_READ && victim_ready) ||
        ((is_fill || is_writeback) && !cache_bus.data_wait) || capture_io || accept_io ||
        upgrade_issue || upgrade_grant || snoop_abort;

    // Uncached/MMIO accesses bypass line allocation and use the outbound
    // request bank above. With a store queue they start only once it is
    // empty, so device accesses follow every older store into the cache.
    // Keep the hart address/size/data stable until hit: response lane
    // extraction still uses that held request. Capture a beat
    // once, clear io_pending on completion, then pulse io_complete so a held
    // MEM request cannot issue the same device side effect twice.
    word_t io_read_data; // Registered, low-packed uncached result returned to MEM.
    beat_t io_shifted;
    byte_mask_t io_mask; // Enabled bytes within the aligned 64-bit uncached beat.
    assign uncached = held_uncached;
    assign capture_io = state == DCACHE_IDLE && !dcache.halt && !dcache.clean && active && !snoop_event &&
        uncached && !io_pending && !io_complete && (!QUEUED || queue_empty);
    assign accept_io = io_pending && !cache_bus.data_wait;

    always_comb case (dcache.size)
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
    assign coherence.request = memory_request_r.request;

    always_comb begin : build_memory_request
        daddr_t refill_address;
        dcache_state_t request_state;
        dcache_state_t after_writeback;
        line_beat_t request_beat;
        logic refill_store; // The refill serves a store and needs sole ownership.

        after_writeback = flushing ? DCACHE_FLUSH : FIRST_FILL;

        // Prepare the next beat while memory is busy. Completion gates the
        // output registers, rather than selecting their wide address/data mux.
        case (state)
            DCACHE_IDLE: begin
                request_state = miss_start_state;
            end

            DCACHE_FLUSH: begin
                request_state = DCACHE_WB_READ;
            end

            DCACHE_WB_READ: begin
                request_state = victim_ready ? FIRST_WB : DCACHE_WB_READ;
            end

            DCACHE_WB_LOW: begin
                request_state = failed_writeback ? after_writeback : next_wb_phase;
            end

            DCACHE_WB_HIGH: begin
                request_state = after_writeback;
            end

            DCACHE_FILL_LOW: begin
                request_state = next_fill_phase;
            end

            DCACHE_FILL_HIGH: begin
                request_state = DCACHE_IDLE;
            end

            DCACHE_UPGRADE: begin
                request_state = upgrade_grant || upgrade_complete ? DCACHE_IDLE : DCACHE_UPGRADE;
            end

            default: begin
                request_state = DCACHE_IDLE;
            end
        endcase
        // State selects the payload before tag matching qualifies its capture.
        // IDLE launches misses; FLUSH launches scan victims. Other phases use
        // the captured miss or writeback context. With a queue, an IDLE
        // capture is a demand load or a drain of a completed store.
        refill_address = state == DCACHE_IDLE ? start_addr : miss_addr;
        if (state == DCACHE_IDLE) begin
            refill_store = QUEUED ? !demand_candidate : dcache.write_enable;
        end
        else begin
            refill_store = miss_write;
        end
        request_beat = '0;
        if ((is_fill && request_state inside {DCACHE_FILL_LOW, DCACHE_FILL_HIGH}) ||
            (is_writeback && request_state inside {DCACHE_WB_LOW, DCACHE_WB_HIGH})) begin
            request_beat = next_transfer_beat;
        end
        memory_request_n = memory_request_r;
        memory_request_n.read = 1'b0;
        memory_request_n.write = 1'b0;
        memory_request_n.request = COHERENT_NONE;
        memory_request_n.mask = '1;

        // Completion captures refill data and launches the next registered
        // beat at the same edge. Write-back beats come from victim_words, which
        // WB_READ fills before the low beat launches.
        case (request_state)
            DCACHE_FILL_LOW, DCACHE_FILL_HIGH: begin
                memory_request_n.read = 1'b1;
                memory_request_n.request = refill_store ? COHERENT_READ_EXCLUSIVE : COHERENT_READ;
                memory_request_n.address = beat_address(refill_address.tag, refill_address.idx, request_beat);
            end

            DCACHE_WB_LOW, DCACHE_WB_HIGH: begin
                memory_request_n.write = 1'b1;
                memory_request_n.request = COHERENT_WRITEBACK;
                memory_request_n.address = beat_address(writeback_set.frames[wb_way].tag, wb_set, request_beat);
                memory_request_n.write_data = victim_words[request_beat];
            end

            DCACHE_UPGRADE: begin
                memory_request_n.request = COHERENT_UPGRADE;
                memory_request_n.address = beat_address(refill_address.tag, refill_address.idx, '0);
            end

            // Idle, scan and terminal states issue no fabric beat.
            default: begin
            end
        endcase

        // A snoop withdraws a request that has completed no beat.
        if (io_pending || failed_fill || snoop_abort) begin
            memory_request_n.read = 1'b0;
            memory_request_n.write = 1'b0;
            memory_request_n.request = COHERENT_NONE;
        end
        if (capture_io) begin
            memory_request_n.read = dcache.read_enable;
            memory_request_n.write = dcache.write_enable;
            memory_request_n.request = COHERENT_NONE;
            memory_request_n.address = dcache.address[31:3];
            memory_request_n.write_data = {32'b0, dcache.write_data} << (8 * dcache.address[2:0]);
            memory_request_n.mask = io_mask;
        end
    end

    // IDLE without a pending uncached beat has no active request, so the
    // payload fields load on every such edge, covering capture_line and
    // capture_io. The read/write/request fields load every edge:
    // capture_line, which arrives last and occurs only in that IDLE case,
    // selects the launch value at the final gate. capture_upgrade leaves the
    // request idle; UPGRADE loads its own payload on its first edge.
    logic request_payload_update;
    (* keep = "true" *) logic request_read_without_capture;
    (* keep = "true" *) logic request_write_without_capture;
    (* keep = "true" *) coherent_request_t request_kind_without_capture;
    assign request_payload_update = (state == DCACHE_IDLE && !io_pending) ||
        (state == DCACHE_WB_READ && victim_ready) ||
        ((is_fill || is_writeback) && !cache_bus.data_wait) || accept_io ||
        upgrade_issue;
    assign request_read_without_capture = request_update_without_capture ?
        memory_request_n.read : memory_request_r.read;
    assign request_write_without_capture = request_update_without_capture ?
        memory_request_n.write : memory_request_r.write;
    assign request_kind_without_capture = request_update_without_capture ?
        memory_request_n.request : memory_request_r.request;

    always_ff @(posedge clk or negedge n_rst) begin : memory_request_registers
        if (!n_rst) begin
            memory_request_r <= '{read: 1'b0, write: 1'b0, request: COHERENT_NONE, address: '0,
                write_data: '0, mask: '1};
        end
        else begin
            memory_request_r.read <= capture_line ? memory_request_n.read : request_read_without_capture;
            memory_request_r.write <= capture_line ? memory_request_n.write : request_write_without_capture;
            memory_request_r.request <= capture_line ? memory_request_n.request : request_kind_without_capture;
            if (request_payload_update) begin
                memory_request_r.address <= memory_request_n.address;
                memory_request_r.write_data <= memory_request_n.write_data;
                memory_request_r.mask <= memory_request_n.mask;
            end
        end
    end
    assign addr = daddr_t'(dcache.address);
    assign probe_addr = daddr_t'(dcache.probe_address);
    assign active = dcache.read_enable || dcache.write_enable;
    // A packed-row write can collide with a probe, and a final refill changes
    // the tag for every word of its line. MEM bypasses the registered event
    // and retains that correction until another probe replaces the snapshot.
    assign tag_event_matches = write_event_valid && write_event_addr.idx == held_probe_addr.idx &&
        (write_event_refill ? write_event_last || word_beat(held_probe_addr.woff) == write_event_beat :
        word_beat(write_event_addr.woff) == word_beat(held_probe_addr.woff));
    // Selects one of four cases prepared for each raw two-way tag comparison
    // result. Conditional operators keep a 4-state result defined when the
    // cases agree, as they do while an unwritten BRAM row returns unknown
    // tags; an index by that comparison would return unknown.
    function automatic logic select_case(input logic [3:0] cases, input logic [1:0] match);
        return match[1] ? (match[0] ? cases[3] : cases[2]) : (match[0] ? cases[1] : cases[0]);
    endfunction

    // The raw comparison of a probed BRAM tag arrives last. Each way's hit is
    // hit_without_probe, or probe_decides with that comparison, so consumers
    // can apply the comparison at their final gate.
    // Line state is read live from the metadata, so a snoop that downgrades
    // or drops a line corrects the held snapshot without a write event.
    // The resident_* vectors use the same comparison with any valid state;
    // the hit_* vectors require ownership for a store.
    logic [DWAYS-1:0] probe_tag_match; // Probed BRAM tag equals the MEM tag; meaningful with probe_decides.
    logic [DWAYS-1:0] probe_decides; // Usable way whose hit is the raw probe comparison.
    logic [DWAYS-1:0] hit_without_probe; // Usable way hit through the saved snapshot or a write event.
    logic [DWAYS-1:0] resident_decides; // Valid way whose residency is the raw probe comparison.
    logic [DWAYS-1:0] resident_without_probe; // Valid way resident through the saved snapshot or a write event.
    for (genvar way = 0; way < DWAYS; way++) begin : lookup
        cache_state_t way_state;
        logic valid_way;
        logic usable_way;
        logic event_override;
        logic snapshot_match; // The way's tag matches, before the line state qualifies it.
        assign way_state = metadata[addr.idx].frames[way].state;
        assign valid_way = way_state != INVALID;
        assign usable_way = dcache.write_enable ? way_state == EXCLUSIVE || way_state == MODIFIED : valid_way;
        // A write event on the probe edge replaces this way's raw tag.
        assign event_override = tag_event_matches && write_event_way == way_t'(way);
        assign snapshot_match = event_override ? write_event_tag_hit : !read_was_probe && saved_probe_match[way];
        assign probe_tag_match[way] = bank_tags[way][0] == addr.tag;
        assign probe_decides[way] = usable_way && read_was_probe && !event_override;
        assign hit_without_probe[way] = usable_way && snapshot_match;
        assign hit[way] = hit_without_probe[way] || (probe_decides[way] && probe_tag_match[way]);
        assign resident_decides[way] = valid_way && read_was_probe && !event_override;
        assign resident_without_probe[way] = valid_way && snapshot_match;
        assign resident[way] = resident_without_probe[way] || (resident_decides[way] && probe_tag_match[way]);
    end
    assign hit_way = matching_way(hit);

    // Each way's candidate word is formatted and merged before hit_way
    // selects one, keeping the tag comparison off the byte lanes. A write
    // event to the held word replaces the snapshot; after the probe cycle the
    // saved word already belongs to the way that hits.
    word_t [DWAYS-1:0] way_word;
    word_t [DWAYS-1:0] way_load_data; // Low-packed, zero-extended load result for that way.
    for (genvar way = 0; way < DWAYS; way++) begin : way_data
        word_t candidate;
        word_t shifted;
        assign way_word[way] = forward_write ? forward_write_word :
            (read_was_probe ? bank_words[way][held_probe_addr.woff[0]] : saved_probe_word);
        assign candidate = QUEUED && forward_load ? queue_forward_word : way_word[way];
        assign shifted = candidate >> (8 * addr.boff);

        always_comb begin
            case (dcache.size)
                ACCESS_BYTE: begin
                    way_load_data[way] = {24'b0, shifted[7:0]};
                end

                ACCESS_HALF: begin
                    way_load_data[way] = {16'b0, shifted[15:0]};
                end

                default: begin
                    way_load_data[way] = candidate;
                end
            endcase
        end
    end
    // The snapshot follows the resident way, which a store to a SHARED line
    // uses after its upgrade even though it cannot hit before.
    assign selected_word = way_word[matching_way(resident)];
    assign is_fill = state == DCACHE_FILL_LOW || state == DCACHE_FILL_HIGH;
    assign is_writeback = state == DCACHE_WB_LOW || state == DCACHE_WB_HIGH;
    assign failed_fill = is_fill && !cache_bus.data_wait && cache_bus.data_error;
    assign failed_writeback = is_writeback && !cache_bus.data_wait && cache_bus.data_error;
    assign beat_high = state == DCACHE_FILL_HIGH || state == DCACHE_WB_HIGH;
    assign next_transfer_beat = transfer_beat + 1'b1;
    assign next_fill_phase = next_transfer_beat == LAST_BEAT ? DCACHE_FILL_HIGH : DCACHE_FILL_LOW;
    assign next_wb_phase = next_transfer_beat == LAST_BEAT ? DCACHE_WB_HIGH : DCACHE_WB_LOW;

    always_ff @(posedge clk or negedge n_rst) begin : transfer_position
        if (!n_rst) begin
            transfer_beat <= '0;
        end
        else if (snoop_abort || (!(is_fill || is_writeback))) begin
            transfer_beat <= '0;
        end
        else if (!cache_bus.data_wait) begin
            transfer_beat <= cache_bus.data_error || beat_high ? '0 : next_transfer_beat;
        end
    end

    assign wb_set = flushing ? flush_idx : miss_addr.idx;
    assign wb_way = flushing ? flush_way : victim_way;
    assign writeback_set = metadata[wb_set];

    function automatic word_t merge_store(
            input word_t old_word,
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

    // A cached hit selects the way matched in MEM; subword data
    // is low-packed and zero-extended for the datapath's signed-load formatter.
    // A covered load returns queue data instead, and an uncached completion
    // returns the saved fabric response.
    // access_fault completes the held access instead of hit: a failed refill
    // (cache_error), an uncached error response, or a store that would enter
    // the queue but whose line is outside installed RAM (absent_store; never queued).
    assign dcache.access_fault = !dcache.halt && !dcache.clean && active &&
        (uncached ? io_complete && io_error : cache_error || absent_store);

    // A queued cache completes a cacheable load in IDLE when it can use the
    // probed way without passing a queued store to the same bytes, or when
    // the queue covers it. A cacheable store completes in IDLE whenever the
    // queue has space: it merges into its owned resident line, or enters the
    // queue on a miss, a SHARED line or behind an overlapping queued store. A
    // full queue holds every store, so store completion never waits for the
    // tag comparison. Cacheable completions wait while snoop_busy.
    assign forward_load = dcache.read_enable && queue_covered;
    assign store_can_queue = dcache.write_enable && !queue_full && !line_absent;
    assign queue_store = store_can_queue && (!(|hit) || queue_overlap);
    // A store to a line outside installed RAM can neither hit nor overlap a
    // queued store (neither can exist), so it faults as soon as the cache is
    // IDLE, even with a full queue.
    assign absent_store = QUEUED && state == DCACHE_IDLE && !snoop_busy && dcache.write_enable && line_absent;
    assign queue_push = QUEUED && state == DCACHE_IDLE && !dcache.halt && !dcache.clean && !snoop_busy &&
        !uncached && queue_store;

    // Completion is evaluated for all four raw probe comparison results, and
    // those results select one case at the last gate. Each case is a
    // completion without a resident way, or one that needs either way to
    // hit. keep stops synthesis from refactoring the cases back behind a
    // shared hit summary.
    (* keep = "true" *) logic hit_without_way; // Uncached response, covered load or store with queue space.
    (* keep = "true" *) logic hit_on_way; // Cached load that completes when a way hits.
    (* keep = "true" *) logic [3:0] hit_cases; // Two-way tag outcomes.
    assign hit_without_way = !dcache.halt && !dcache.clean && active && (uncached
        ? io_complete && !io_error
        : state == DCACHE_IDLE && !snoop_busy && QUEUED &&
            (dcache.write_enable ? store_can_queue : forward_load));
    assign hit_on_way = !dcache.halt && !dcache.clean && active && !uncached && state == DCACHE_IDLE &&
        !snoop_busy && (!QUEUED || (!dcache.write_enable && !queue_overlap));
    if (DWAYS == 2) begin : two_way_completion
        for (genvar match = 0; match < 4; match++) begin : completion_cases
            logic [1:0] case_hit;
            assign case_hit = hit_without_probe | (probe_decides & 2'(match));
            logic [1:0] case_resident;
            assign case_resident = resident_without_probe | (resident_decides & 2'(match));
            // With a queue, only loads complete on a way, and a resident way serves them.
            assign hit_cases[match] = hit_without_way || (hit_on_way && (QUEUED ? |case_resident : |case_hit));
        end
        assign dcache.hit = select_case(hit_cases, probe_tag_match);
    end
    else begin : completion_on_hit
        assign hit_cases = '0;
        assign dcache.hit = hit_without_way || (hit_on_way && (QUEUED ? |resident : |hit));
    end

    assign dcache.read_data = uncached ? io_read_data : way_load_data[matching_way(resident)];

    // State ownership, by concern, with the owning blocks in brackets:
    // - Probe and snapshot [probe_cases, probe_address_register,
    //   probe_address_classes, hold_probe_read]: an accepted probe takes the
    //   BRAM read port ahead of snoop and service reads, and its edge
    //   registers MEM's held address and address class. The banks present
    //   every way's words and tags after that edge; word selection and tag
    //   comparison are combinational, and hold_probe_read saves them on the
    //   following edge. Live metadata qualifies the saved matches. Each bank
    //   write is recorded [write_event_registers, write_event_fields] so MEM
    //   corrects that snapshot until the next probe. completion_cases forms
    //   dcache.hit.
    // - Snoop [snoop_command_registers, snoop_registers]: registers the
    //   command, looks the line up, reads it into snoop_line and holds the
    //   answer; snoop_busy holds cacheable hart completions.
    //   metadata_registers applies its line-state change. A snoop that hits
    //   a resident line can abandon a line operation before its first beat
    //   completes and return the controller to IDLE, or FLUSH while flushing.
    // - Drain [drain_path, capture_cases]: drain_request holds only on IDLE
    //   edges where MEM completes nothing. drain_hit merges the head;
    //   capture_drain starts its refill through capture_line and sets
    //   draining; capture_upgrade moves IDLE to UPGRADE. The head pops once:
    //   on its direct merge, on its merge after an upgrade, or when its
    //   refill completes or fails.
    // - Miss and refill [miss_context, capture_cases, select_victim,
    //   victim_beats, build_memory_request, memory_request_registers,
    //   format_refill]: capture_line moves IDLE to WB_READ for a MODIFIED
    //   victim or to FILL_LOW; these blocks hold the miss, save the victim
    //   and drive each outbound beat. A failed demand refill raises
    //   cache_error.
    // - Bank write [prepare_data_write]: one source per edge, a refill beat,
    //   a MEM store hit, a drain hit or an upgrade's head merge.
    // - Line state [cache_sets]: write-back and refill results, store
    //   merges, depth-zero upgrade grants and snoops.
    // - Replacement history follows resident accesses and successful line
    //   installations. A queued store touches its line when it drains.
    // Controller: IDLE serves probe hits or selects a victim. WB_READ
    // collects unsaved rows and launches write-back when its first beat is
    // saved and all other beats are saved or arriving. WB_LOW and FILL_LOW
    // advance each nonfinal beat. WB_HIGH finishes a write-back and
    // FILL_HIGH installs a refill. An eight-byte line uses only HIGH.
    // A store miss merges its saved bytes into the matching refill word below
    // before installing the line. FLUSH scans MODIFIED ways using the same WB
    // states. CLEAN holds the completion handshake. The hart holds halt until
    // reset for terminal completion; releasing clean resumes IDLE. Both paths
    // preserve valid lines. A failed write-back drops its line and continues
    // as if it had succeeded; failed_fill returns to IDLE from any beat.
    // A head store that misses uses the same WB/FILL states with draining set.
    // UPGRADE acquires ownership of a resident SHARED line. A snoop that hits
    // this cache can withdraw a transfer before any beat completes. The
    // cache returns to IDLE, or FLUSH during maintenance.
    always_comb begin : controller
        state_without_capture = state;
        next_victim_way = victim_way;
        next_flushing = flushing;
        next_flush_idx = flush_idx;
        next_flush_way = flush_way;
        next_flushed = dcache.flushed;
        next_clean_done = dcache.clean_done;
        case (state)
            // A drain miss starts only when no hart access can be served.
            // Maintenance waits for uncached I/O and for an empty queue, so it
            // never coincides with a drain capture, and a demand miss never
            // coincides with clean or halt. capture_line selects
            // miss_start_state below; the victim depends only on start_addr.
            DCACHE_IDLE: begin
                next_victim_way = start_demand ? demand_victim_way : drain_victim_way;
                if ((dcache.halt || dcache.clean) && !io_pending && (!QUEUED || queue_empty)) begin
                    // Restart the scan for every maintenance operation. Halt
                    // has priority and retains the terminal completion state.
                    next_flushing = 1;
                    next_flush_idx = '0;
                    next_clean_done = 0;
                    state_without_capture = DCACHE_FLUSH;
                end
            end

            // Launch once every victim beat is ready, so the bus sees
            // the line write-back without a gap even while probes hold the
            // read port.
            DCACHE_WB_READ: begin
                if (victim_ready) begin
                    state_without_capture = FIRST_WB;
                end
            end

            // A successful nonfinal beat advances the request. A failure drops the line.
            DCACHE_WB_LOW: begin
                if (!cache_bus.data_wait) begin
                    if (cache_bus.data_error) begin
                        state_without_capture = flushing ? DCACHE_FLUSH : FIRST_FILL;
                    end
                    else begin
                        state_without_capture = next_wb_phase;
                    end
                end
            end

            // Completing the final beat cleans or drops the line; resume the
            // scan or start refill.
            DCACHE_WB_HIGH: begin
                if (!cache_bus.data_wait) begin
                    state_without_capture = flushing ? DCACHE_FLUSH : FIRST_FILL;
                end
            end

            // Capture this beat, merging any saved store bytes it contains.
            DCACHE_FILL_LOW: begin
                if (!cache_bus.data_wait) begin
                    state_without_capture = next_fill_phase;
                end
            end

            // Capture the final beat and install the line for the held access.
            DCACHE_FILL_HIGH: begin
                if (!cache_bus.data_wait) begin
                    state_without_capture = DCACHE_IDLE;
                end
            end

            // Revisit the set until all ways are clean. A snoop edge postpones
            // a capture and rescans the set.
            DCACHE_FLUSH: begin
                if (capture_flush) begin
                    next_flush_way = flush_candidate;
                    state_without_capture = DCACHE_WB_READ;
                end
                else if (flush_pending) begin
                    state_without_capture = DCACHE_FLUSH;
                end
                else if (flush_idx == DIDX_W'(NUM_SETS-1)) begin
                    if (dcache.halt) begin
                        next_flushed = 1;
                    end
                    else begin
                        next_clean_done = 1;
                    end
                    state_without_capture = DCACHE_CLEAN;
                end
                else begin
                    next_flush_idx = flush_idx + 1'b1;
                end
            end

            // Hold clean_done until clean drops; halt keeps flushed asserted until reset.
            DCACHE_CLEAN: begin
                if (dcache.halt) begin
                    next_flushed = 1;
                end
                else if (!dcache.clean) begin
                    next_clean_done = 0;
                    next_flushing = 0;
                    state_without_capture = DCACHE_IDLE;
                end
            end

            // Issue the request on the first edge; the edge after the grant
            // acquires the line and returns to IDLE.
            DCACHE_UPGRADE: begin
                if (upgrade_complete) begin
                    state_without_capture = DCACHE_IDLE;
                end
            end

            default: begin
                state_without_capture = DCACHE_IDLE;
            end
        endcase
        if (failed_fill) begin
            state_without_capture = DCACHE_IDLE;
        end
        if (snoop_abort) begin
            state_without_capture = flushing ? DCACHE_FLUSH : DCACHE_IDLE;
        end
    end

    // capture_line and capture_upgrade occur only in IDLE without
    // maintenance and exclude each other, so they select between prepared
    // states at the last gate.
    assign miss_start_state = start_dirty ? DCACHE_WB_READ : FIRST_FILL;
    assign next_state = capture_line ? miss_start_state :
        (capture_upgrade ? DCACHE_UPGRADE : state_without_capture);

    // Format the live store and each refill word once. Fixed register
    // destinations below avoid a wide variable-index next-cache write mux.
    // Stores merge into each way's candidate word; the way that hits only
    // enables its banks, so the tag comparison stays off the write data.
    word_t [DWAYS-1:0] hit_store_words; // MEM store merged into each way's held word.
    word_t [1:0] fill_words;
    logic fill_complete;
    logic writeback_complete;
    logic store_hit;
    way_t drain_way; // Resident way of the head store's line.
    word_t [DWAYS-1:0] drain_store_words; // Head store merged into each way's service word.
    logic store_write; // One store merges into a resident word this edge: MEM's or the head's.
    logic [DIDX_W-1:0] store_set;
    way_t store_way;
    logic [DBLK_W-1:0] store_word_idx;
    word_t [DWAYS-1:0] store_words; // A hart or drain store's merged word for each way.
    word_t [DWAYS-1:0] merge_words; // The merging store's word for each way, including an upgrade's head.
    for (genvar way = 0; way < DWAYS; way++) begin : merge_hit_store
        assign hit_store_words[way] = merge_store(way_word[way], dcache.write_data, dcache.size, addr.boff);
    end
    assign fill_complete = is_fill && !cache_bus.data_wait && !cache_bus.data_error;
    assign writeback_complete = is_writeback && !cache_bus.data_wait && !cache_bus.data_error && beat_high;
    // Prepare or drain the head while the cache is idle and MEM completes
    // nothing. A resident head waits for its shared-port snapshot before merging.
    // A waiting MEM access (queue full, uncovered overlap, uncached behind the
    // queue) and clean/halt therefore make the queue progress.
    // A demand load miss or uncached capture starts first. Each head store
    // pops exactly once: on its hit merge, or when its refill completes or
    // fails. MEM store hits and drain hits never share an edge: a drain starts
    // only on an edge where MEM completes nothing. Without a queue, the shared
    // store port and miss start are the MEM access's own signals, so depth 0
    // elaborates the queue-less cache.
    if (QUEUED) begin : drain_path
        logic request_waits_for_queue;
        word_t [DWAYS-1:0] upgrade_words; // Head store merged into each way's word; loads on IDLE edges.
        // Split like the MEM lookup: the raw service-tag comparison is late.
        // A head merges only into an owned line; a resident SHARED line
        // upgrades first and a missing line refills.
        for (genvar way = 0; way < DWAYS; way++) begin : head_lookup
            cache_state_t way_state;
            logic valid_way;
            logic owned_way;
            logic event_override;
            logic event_tag_hit;
            assign way_state = metadata[head_addr.idx].frames[way].state;
            assign valid_way = way_state != INVALID;
            assign owned_way = way_state == EXCLUSIVE || way_state == MODIFIED;
            assign event_override = service_write_matches && write_event_way == way_t'(way);
            assign event_tag_hit = write_event_addr.tag == head_addr.tag;
            assign head_tag_match[way] = bank_tags[way][0] == head_addr.tag;
            assign head_decides[way] = owned_way && !event_override;
            assign head_hit_without_service[way] = owned_way && event_override && event_tag_hit;
            assign head_hit[way] = head_hit_without_service[way] || (head_decides[way] && head_tag_match[way]);
            assign head_resident_decides[way] = valid_way && !event_override;
            assign head_resident_without_service[way] = valid_way && event_override && event_tag_hit;
            assign head_resident[way] = head_resident_without_service[way] ||
                (head_resident_decides[way] && head_tag_match[way]);
        end
        assign cache_access = state == DCACHE_IDLE && !dcache.halt && !dcache.clean && active && !snoop_busy &&
            !uncached && (|hit) && !queue_overlap && !forward_load &&
            !(dcache.write_enable && queue_full);
        assign store_hit = cache_access && dcache.write_enable;
        // A load without overlap either hits or starts its refill, and a
        // store waits exactly while the queue is full, so drain eligibility
        // never depends on the tag comparison.
        assign request_waits_for_queue = uncached ? !io_complete :
            !cache_error && !(dcache.write_enable && line_absent) &&
            (dcache.write_enable ? queue_full : queue_overlap && !queue_covered);
        assign drain_request = !queue_empty && state == DCACHE_IDLE && !io_pending && !snoop_event &&
            (dcache.halt || dcache.clean || !active || request_waits_for_queue);
        assign drain_hit = drain_request && (|head_hit) && head_data_ready;
        assign capture_drain = drain_request && head_tags_ready && !(|head_resident);
        // A demand refill and a queue drain are mutually exclusive before
        // their tag results arrive. Capture enables qualify this context.
        assign start_addr = demand_candidate ? addr : head_addr;
        assign drain_done = draining && ((fill_complete && beat_high) || failed_fill);
        // The head merges on the edge after the grant, before any snoop can
        // take the line back.
        assign upgrade_merge = upgrade_complete;
        // The pop is evaluated for all four raw head comparison results,
        // which select one case at the last gate.
        if (DWAYS == 2) begin : two_way_pop
            (* keep = "true" *) logic [3:0] pop_cases;
            for (genvar match = 0; match < 4; match++) begin : pop_on_match
                assign pop_cases[match] = drain_done || upgrade_merge || (drain_store_candidate &&
                    |(head_hit_without_service | (head_decides & 2'(match))));
            end
            assign queue_pop = select_case(pop_cases, head_tag_match);
        end
        else begin : pop_on_hit
            assign queue_pop = drain_done || upgrade_merge || drain_hit;
        end
        assign drain_way = matching_way(head_hit);
        for (genvar way = 0; way < DWAYS; way++) begin : merge_drain_store
            assign drain_store_words[way] = merge_store(service_words[way][head_addr.woff[0]],
                head_data, head_size, head_addr.boff);
        end

        // capture_upgrade requires head_data_ready, so the IDLE edge that
        // starts UPGRADE saves the merged head word. No local write reaches
        // a SHARED line, and a snoop that drops it withdraws the upgrade.
        always_ff @(posedge clk) begin : upgrade_data
            if (state == DCACHE_IDLE) begin
                upgrade_words <= drain_store_words;
            end
        end
        assign head_store = drain_request || state == DCACHE_UPGRADE;
        assign store_write = store_hit || drain_hit || upgrade_merge;
        assign store_set = head_store ? head_addr.idx : addr.idx;
        assign store_word_idx = head_store ? head_addr.woff : addr.woff;
        assign store_way = drain_request ? drain_way : (state == DCACHE_UPGRADE ? upgrade_way : hit_way);
        // The upgrade's saved word joins the data beside the refill select.
        assign store_words = drain_request ? drain_store_words : hit_store_words;
        assign merge_words = state == DCACHE_UPGRADE ? upgrade_words : store_words;
    end
    else begin : no_drain_path
        assign head_hit = '0;
        assign head_tag_match = '0;
        assign head_decides = '0;
        assign head_hit_without_service = '0;
        assign head_resident = '0;
        assign head_resident_decides = '0;
        assign head_resident_without_service = '0;
        assign cache_access = dcache.hit && !uncached;
        assign store_hit = dcache.hit && !uncached && dcache.write_enable;
        assign drain_request = 1'b0;
        assign drain_hit = 1'b0;
        assign capture_drain = 1'b0;
        assign start_addr = addr;
        assign drain_done = 1'b0;
        assign upgrade_merge = 1'b0;
        assign queue_pop = 1'b0;
        assign drain_way = '0;
        assign drain_store_words = '0;
        assign head_store = 1'b0;
        assign store_write = store_hit;
        assign store_set = addr.idx;
        assign store_way = hit_way;
        assign store_word_idx = addr.woff;
        assign store_words = hit_store_words;
        assign merge_words = hit_store_words;
    end
    // Demand, drain and upgrade captures are evaluated for all four raw
    // results of their own tag comparison, which select one case at the last
    // gate; keep holds that structure. A store needs ownership: without a
    // queue, a held store to a SHARED line upgrades instead of refilling.
    logic capture_miss; // A demand miss captures its line this edge.
    if (DWAYS == 2) begin : two_way_capture
        (* keep = "true" *) logic [3:0] capture_miss_cases;
        (* keep = "true" *) logic [3:0] capture_drain_cases;
        (* keep = "true" *) logic [3:0] capture_upgrade_cases;
        for (genvar match = 0; match < 4; match++) begin : capture_cases
            logic [1:0] case_hit;
            logic [1:0] case_resident;
            logic [1:0] case_head_hit;
            logic [1:0] case_head_resident;
            assign case_hit = hit_without_probe | (probe_decides & 2'(match));
            assign case_resident = resident_without_probe | (resident_decides & 2'(match));
            assign case_head_hit = head_hit_without_service | (head_decides & 2'(match));
            assign case_head_resident = head_resident_without_service | (head_resident_decides & 2'(match));
            assign capture_miss_cases[match] = state == DCACHE_IDLE && demand_candidate && !cache_error &&
                !snoop_event && !(|case_resident);
            assign capture_drain_cases[match] = QUEUED && drain_request && head_tags_ready && !(|case_head_resident);
            if (QUEUED) begin : queued_upgrade
                assign capture_upgrade_cases[match] = drain_request && head_data_ready &&
                    (|case_head_resident) && !(|case_head_hit);
            end
            else begin : held_upgrade
                assign capture_upgrade_cases[match] = state == DCACHE_IDLE && !dcache.halt && !dcache.clean &&
                    dcache.write_enable && !uncached && !snoop_busy && (|case_resident) && !(|case_hit);
            end
        end
        assign capture_miss = select_case(capture_miss_cases, probe_tag_match);
        assign capture_line = capture_miss || select_case(capture_drain_cases, head_tag_match);
        assign capture_upgrade = select_case(capture_upgrade_cases, QUEUED ? head_tag_match : probe_tag_match);
    end
    else begin : capture_on_hit
        assign capture_miss = state == DCACHE_IDLE && demand_candidate && !cache_error && !snoop_event && !(|resident);
        assign capture_line = capture_miss || capture_drain;
        if (QUEUED) begin : queued_upgrade
            assign capture_upgrade = drain_request && head_data_ready && (|head_resident) && !(|head_hit);
        end
        else begin : held_upgrade
            assign capture_upgrade = state == DCACHE_IDLE && !dcache.halt && !dcache.clean && dcache.write_enable &&
                !uncached && !snoop_busy && (|resident) && !(|hit);
        end
    end

    // The upgrading way: the queue head's resident way, or the held store's.
    always_ff @(posedge clk) begin : upgrade_context
        if (state == DCACHE_IDLE) begin
            upgrade_way <= matching_way(QUEUED ? head_resident : resident);
        end
    end

    // Write allocation changes only the addressed word/byte lanes of the
    // returning line. The remaining refill bytes retain the fabric's values.
    for (genvar half = 0; half < 2; half++) begin : format_refill
        assign fill_words[half] = miss_write && word_beat(miss_addr.woff) == transfer_beat && miss_addr.woff[0] == 1'(half)
            ? merge_store(cache_bus.data_read_data[32*half +: 32],
            miss_write_data, miss_size, miss_addr.boff)
            : cache_bus.data_read_data[32*half +: 32];
    end

    // Each way has two packed-word banks, retaining one 64-bit write per edge.
    // EX probes read every way with priority over background reads.
    // The actual read index qualifies service data, including a probe that
    // happens to fetch a needed victim beat. Write events bypass collisions.
    assign probe_data_index = row_index(probe_addr.idx, word_beat(probe_addr.woff));
    // Demand and queue lookups run in parallel from registered addresses.
    // Capture the winning way and keep it through write-back and refill.
    assign start_demand = !QUEUED || demand_candidate;
    logic [DWAYS-1:0] demand_valid;
    logic [DWAYS-1:0] drain_valid;
    for (genvar way = 0; way < DWAYS; way++) begin : validity
        assign demand_valid[way] = metadata[addr.idx].frames[way].state != INVALID;
        assign drain_valid[way] = metadata[head_addr.idx].frames[way].state != INVALID;
    end

    update_t update_kind;
    logic [DIDX_W-1:0] update_set;
    way_t update_way;
    always_comb begin : replacement_event
        update_kind = IDLE;
        update_set = wb_set;
        update_way = wb_way;
        if (snoop_drop) begin
            update_kind = INVALIDATE;
            update_set = snoop_addr.idx;
            update_way = snoop_hit_way;
        end
        else if (failed_fill || failed_writeback) begin
            update_kind = INVALIDATE;
        end
        else if (fill_complete && beat_high) begin
            update_kind = INSERT;
        end
        else if (cache_access) begin
            update_kind = TOUCH;
            update_set = addr.idx;
            update_way = hit_way;
        end
        else if (drain_hit || upgrade_merge) begin
            update_kind = TOUCH;
            update_set = head_addr.idx;
            update_way = upgrade_merge ? upgrade_way : drain_way;
        end
    end

    cache_replacement #(
        .INDEX_W(DIDX_W),
        .WAYS(DWAYS),
        .PORTS(2),
        .POLICY(POLICY),
        .LEVELS(PLRU_LEVELS),
        .SEED(RANDOM_SEED)
    ) replacement (
        .clk(clk),
        .n_rst(n_rst),
        .lookup_set({head_addr.idx, addr.idx}),
        .valid_ways({drain_valid, demand_valid}),
        .victim_way({drain_victim_way, demand_victim_way}),
        .update_kind(update_kind),
        .update_set(update_set),
        .update_way(update_way)
    );

    assign demand_set = metadata[addr.idx];
    assign drain_set = metadata[head_addr.idx];
    assign demand_dirty = demand_set.frames[demand_victim_way].state == MODIFIED;
    assign drain_dirty = drain_set.frames[drain_victim_way].state == MODIFIED;
    assign start_dirty = start_demand ? demand_dirty : drain_dirty;
    assign head_tags_ready = service_valid && DIDX_W'(service_index_r >> $clog2(LINE_BEATS)) == head_addr.idx;
    assign head_data_ready = service_valid && service_index_r ==
        row_index(head_addr.idx, word_beat(head_addr.woff));
    assign head_service_beat = LINE_BEATS > 1 && word_beat(head_addr.woff) == '0
        ? line_beat_t'(1) : word_beat(head_addr.woff);
    assign demand_writeback_ready = service_valid && service_index_r == row_index(addr.idx, '0);
    assign drain_writeback_ready = service_valid && service_index_r == row_index(head_addr.idx, '0);
    assign miss_writeback_ready = start_demand ? demand_writeback_ready : drain_writeback_ready;
    assign flush_writeback_ready = service_valid && service_index_r ==
        row_index(flush_idx, '0);

    // A probe takes effect with MEM's completion, which the raw probe
    // comparison decides last. probe_taken and the read index are evaluated
    // for each comparison result, like hit_cases, and the result selects one
    // at the last gate; keep holds that structure.
    data_index_t background_read_index; // Snoop row, else the scheduled service read.
    assign background_read_index = snoop_read ? row_index(snoop_addr.idx, snoop_read_beat) : service_index;
    if (DWAYS == 2) begin : two_way_probe
        (* keep = "true" *) logic [3:0] probe_taken_cases;
        (* keep = "true" *) data_index_t [3:0] read_index_cases;
        data_index_t way_one_hit;
        data_index_t way_one_miss;
        for (genvar match = 0; match < 4; match++) begin : probe_cases
            assign probe_taken_cases[match] = dcache.probe_accept && (!active || hit_cases[match]);
            assign read_index_cases[match] = probe_taken_cases[match] ? probe_data_index : background_read_index;
        end
        assign probe_taken = select_case(probe_taken_cases, probe_tag_match);
        assign way_one_hit = probe_tag_match[0] ? read_index_cases[3] : read_index_cases[2];
        assign way_one_miss = probe_tag_match[0] ? read_index_cases[1] : read_index_cases[0];
        assign bank_read_index = probe_tag_match[1] ? way_one_hit : way_one_miss;
    end
    else begin : probe_selection
        assign probe_taken = dcache.probe_accept && (!active || dcache.hit);
        assign bank_read_index = probe_taken ? probe_data_index : background_read_index;
    end
    // Commit qualifiers enable the write port after its address and tag settle.
    assign bank_write_index = is_fill ? row_index(miss_addr.idx, transfer_beat) :
        row_index(store_set, word_beat(store_word_idx));
    assign bank_write_tag = is_fill ? miss_addr.tag : store_addr.tag;
    assign service_write_matches = write_event_valid && service_index_r ==
        row_index(write_event_addr.idx, write_event_refill ? write_event_beat : word_beat(write_event_addr.woff));

    // IDLE and FLUSH save whichever row of the candidate victim is ready.
    // WB_READ collects the rest and the buffer holds through write-back.
    // Service data includes write-event bypasses.
    logic [DIDX_W-1:0] victim_set;
    way_t victim_line_way;
    logic victim_search; // IDLE and FLUSH replace the buffer each edge.
    line_beat_t victim_next_read;
    always_comb begin : select_victim
        case (state)
            DCACHE_IDLE: begin
                victim_set = start_addr.idx;
                victim_line_way = start_demand ? demand_victim_way : drain_victim_way;
            end

            DCACHE_FLUSH: begin
                victim_set = flush_idx;
                victim_line_way = flush_candidate;
            end

            default: begin
                victim_set = wb_set;
                victim_line_way = wb_way;
            end
        endcase
    end
    assign victim_search = state == DCACHE_IDLE || state == DCACHE_FLUSH;
    for (genvar beat = 0; beat < LINE_BEATS; beat++) begin : victim_beats
        assign victim_arriving[beat] = service_valid && service_index_r == row_index(victim_set, line_beat_t'(beat));

        always_ff @(posedge clk or negedge n_rst) begin : held_flag
            if (!n_rst) begin
                victim_held[beat] <= 1'b0;
            end
            else if (victim_search) begin
                victim_held[beat] <= victim_arriving[beat];
            end
            else if (state == DCACHE_WB_READ) begin
                victim_held[beat] <= victim_held[beat] || victim_arriving[beat];
            end
        end

        always_ff @(posedge clk) begin : saved_beat
            if (victim_arriving[beat] && (victim_search || (state == DCACHE_WB_READ && !victim_held[beat]))) begin
                victim_words[beat] <= service_words[victim_line_way];
            end
        end
    end
    assign victim_ready = victim_held[0] && (&(victim_held | victim_arriving));

    always_comb begin
        victim_next_read = '0;
        for (int beat = LINE_BEATS - 1; beat >= 0; beat--) begin
            if (!(victim_held[beat] || victim_arriving[beat])) begin
                victim_next_read = line_beat_t'(beat);
            end
        end
    end

    // A bank write is a refill beat, a MEM store hit, a drain hit or an
    // upgrade's head merge; the store sources never share an edge and never
    // coincide with a refill.
    // Each store enable is its way's hit: an early part, or an early
    // qualifier with the raw tag comparison, which keep holds at the last
    // gate.
    (* keep = "true" *) logic [DWAYS-1:0][1:0] write_without_match;
    (* keep = "true" *) logic [DWAYS-1:0][1:0] write_on_probe_match;
    (* keep = "true" *) logic [DWAYS-1:0][1:0] write_on_head_match;
    assign mem_store_candidate = state == DCACHE_IDLE && !dcache.halt && !dcache.clean && !snoop_busy &&
        dcache.write_enable && !uncached && !queue_overlap && !queue_full;
    assign drain_store_candidate = drain_request && head_data_ready;

    always_comb begin : prepare_data_write
        // Data is prepared independently of the hit-qualified write enable.
        for (int way = 0; way < DWAYS; way++) begin
            if (is_fill) begin
                data_write_words[way] = fill_words;
            end
            else if (QUEUED && state == DCACHE_UPGRADE) begin
                data_write_words[way] = {merge_words[way], merge_words[way]};
            end
            else begin
                data_write_words[way] = {store_words[way], store_words[way]};
            end
            for (int bank = 0; bank < 2; bank++) begin
                write_without_match[way][bank] = (fill_complete && victim_way == way_t'(way)) ||
                    (upgrade_merge && head_addr.woff[0] == 1'(bank) && upgrade_way == way_t'(way)) ||
                    (mem_store_candidate && addr.woff[0] == 1'(bank) && hit_without_probe[way]) ||
                    (drain_store_candidate && head_addr.woff[0] == 1'(bank) && head_hit_without_service[way]);
                write_on_probe_match[way][bank] = mem_store_candidate && addr.woff[0] == 1'(bank) &&
                    probe_decides[way];
                write_on_head_match[way][bank] = drain_store_candidate && head_addr.woff[0] == 1'(bank) &&
                    head_decides[way];
                data_write_enable[way][bank] = write_without_match[way][bank] ||
                    (write_on_probe_match[way][bank] && probe_tag_match[way]) ||
                    (write_on_head_match[way][bank] && head_tag_match[way]);
            end
        end
    end

    // Background reads prepare the next snapshot while writes commit through
    // their independent port. EX probes keep priority over these reads.
    always_comb begin : schedule_data_read
        service_index = service_index_r;
        if (state == DCACHE_WB_READ) begin
            service_index = row_index(wb_set, victim_next_read);
        end
        else if (state == DCACHE_IDLE && demand_dirty && demand_candidate && !cache_error) begin
            // A line operation may start this edge with a MODIFIED victim, and
            // IDLE saves the victim row the port presents. Prepare the next row
            // whether or not the late capture decision starts the operation.
            // A demand miss and a drain never compete on one edge, so each
            // reads its own candidate's lookup.
            service_index = row_index(addr.idx, LINE_BEATS > 1 && miss_writeback_ready ? line_beat_t'(1) : '0);
        end
        else if (QUEUED && state == DCACHE_IDLE && drain_dirty && drain_request) begin
            service_index = row_index(head_addr.idx, miss_writeback_ready ? head_service_beat : '0);
        end
        else if (state == DCACHE_FLUSH) begin
            service_index = row_index(flush_idx, LINE_BEATS > 1 && capture_flush && flush_writeback_ready
                ? line_beat_t'(1) : '0);
        end
        else if (QUEUED && !queue_empty) begin
            service_index = row_index(head_addr.idx, word_beat(head_addr.woff));
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin : service_context
        if (!n_rst) begin
            service_index_r <= '0;
            service_valid <= 1'b0;
            read_was_probe <= 1'b0;
        end
        else begin
            service_index_r <= bank_read_index;
            service_valid <= 1'b1;
            read_was_probe <= probe_taken;
        end
    end

    // MEM consumes the RAM output on the probe cycle. Save its selected word
    // and each way's tag comparison before a background read replaces the
    // output, then apply later writes to that same snapshot. The held access
    // keeps its address until completion, so the saved comparison stays
    // current. Tag corrections have priority over the raw read when a packed
    // row changes on the probe edge.
    always_ff @(posedge clk) begin : hold_probe_read
        if (read_was_probe || forward_write) begin
            saved_probe_word <= selected_word;
        end
        for (int way = 0; way < DWAYS; way++) begin
            if (read_was_probe) begin
                saved_probe_match[way] <= probe_tag_match[way];
            end
            if (tag_event_matches && write_event_way == way_t'(way)) begin
                saved_probe_match[way] <= write_event_tag_hit;
            end
        end
    end

    for (genvar way = 0; way < DWAYS; way++) begin : storage_ways
        for (genvar bank = 0; bank < 2; bank++) begin : data_banks
            assign service_words[way][bank] = service_write_matches && write_event_way == way_t'(way) &&
                (write_event_refill || write_event_addr.woff[0] == 1'(bank))
                ? (write_event_refill ? write_event_words[bank] : write_event_words[0])
                : bank_words[way][bank];
            // Each packed record fits one 72-bit simple-dual-port block RAM.
            (* keep_hierarchy = "yes" *) dcache_word_bank #(.INDEX_W(DATA_INDEX_W), .TAG_W(DTAG_W)) storage (
                .clk(clk),
                .read_index(bank_read_index),
                .write_index(bank_write_index),
                .write_enable(data_write_enable[way][bank]),
                .write_tag(bank_write_tag),
                .write_data(data_write_words[way][bank]),
                .read_tag(bank_tags[way][bank]),
                .read_word(bank_words[way][bank])
            );
        end
    end

    // Writes are recorded independently of EX. MEM compares this event with
    // its held address, bypasses same-edge RAM collisions and remembers a
    // correction while a queue drain stalls that access. The installing
    // beat forwards any earlier word from refill_words.
    assign held_probe_addr = daddr_t'(held_probe_address);
    assign store_addr = head_store ? head_addr : addr;
    assign forward_write = write_event_valid && write_event_tag_hit &&
        held_probe_addr.idx == write_event_addr.idx &&
        (write_event_refill ? write_event_last || word_beat(held_probe_addr.woff) == write_event_beat :
        held_probe_addr.woff == write_event_addr.woff);
    assign forward_write_word = write_event_refill
        ? (word_beat(held_probe_addr.woff) == write_event_beat
            ? write_event_words[held_probe_addr.woff[0]]
            : refill_words[word_beat(held_probe_addr.woff)][held_probe_addr.woff[0]])
        : write_event_words[0];

    always_ff @(posedge clk) begin : refill_snapshot
        if (fill_complete && !beat_high) begin
            refill_words[transfer_beat] <= fill_words;
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin : write_event_registers
        if (!n_rst) begin
            write_event_valid <= 1'b0;
        end
        else begin
            write_event_valid <= store_write || fill_complete;
        end
    end

    // Every consumer qualifies these fields with write_event_valid, so they
    // load on every edge and the late store_write gates only the valid bit.
    // The tag comparison with the next resident access (a newly accepted
    // probe, otherwise the held one) is registered with the event, so MEM
    // reads it as a flip-flop.
    daddr_t event_source_addr;
    logic event_probe_tag_hit;
    logic event_held_tag_hit;
    // The event way is the refill victim or the merging store's way, which
    // follows a raw tag comparison; keep holds that comparison at the last
    // gate instead of sharing the metadata update logic.
    way_t event_way;
    if (DWAYS == 2) begin : two_way_event
        (* keep = "true" *) logic event_way_without_match;
        (* keep = "true" *) logic event_way_on_probe_match;
        (* keep = "true" *) logic event_way_on_head_match;
        assign event_way_without_match = fill_complete ? victim_way :
            (drain_request ? head_hit_without_service[1] :
            (QUEUED && state == DCACHE_UPGRADE ? upgrade_way : hit_without_probe[1]));
        assign event_way_on_probe_match = !fill_complete && !head_store && probe_decides[1];
        assign event_way_on_head_match = !fill_complete && drain_request && head_decides[1];
        assign event_way = event_way_without_match || (event_way_on_probe_match && probe_tag_match[1]) ||
            (event_way_on_head_match && head_tag_match[1]);
    end
    else begin : select_event_way
        assign event_way = fill_complete ? victim_way : store_way;
    end

    assign event_source_addr = fill_complete ? miss_addr : store_addr;
    assign event_probe_tag_hit = event_source_addr.tag == probe_addr.tag;
    assign event_held_tag_hit = event_source_addr.tag == held_probe_addr.tag;

    always_ff @(posedge clk) begin : write_event_fields
        write_event_refill <= fill_complete;
        write_event_last <= beat_high;
        write_event_beat <= transfer_beat;
        write_event_way <= event_way;
        write_event_addr <= event_source_addr;
        write_event_tag_hit <= probe_taken ? event_probe_tag_hit : event_held_tag_hit;
        write_event_words <= fill_complete ? fill_words : {32'b0, merge_words[event_way]};
    end

    always_ff @(posedge clk or negedge n_rst) begin : probe_address_register
        if (!n_rst) begin
            held_probe_address <= '0;
        end
        else if (probe_taken) begin
            held_probe_address <= dcache.probe_address;
        end
    end

`ifndef SYNTHESIS
    // Benches inspect lines and the held tag comparisons. Each frame pairs its
    // state with the register tag copy, which changes with the state when a
    // line installs; the data words are the packed BRAM words, which a refill
    // replaces beat by beat.
    logic [DWAYS-1:0] probe_matches;
    dcache_set_t [NUM_SETS-1:0] cache;
    for (genvar way = 0; way < DWAYS; way++) begin : inspection_probe_matches
        assign probe_matches[way] = read_was_probe ? probe_tag_match[way] : saved_probe_match[way];
    end
    for (genvar set_idx = 0; set_idx < NUM_SETS; set_idx++) begin : inspection_sets
        for (genvar way = 0; way < DWAYS; way++) begin : ways
            assign cache[set_idx].frames[way].state = metadata[set_idx].frames[way].state;
            assign cache[set_idx].frames[way].tag = metadata[set_idx].frames[way].tag;
            for (genvar word_idx = 0; word_idx < (DLINE_BYTES / 4); word_idx++) begin : words
                assign cache[set_idx].frames[way].data[word_idx] =
                    storage_ways[way].data_banks[word_idx % 2].storage.records.storage[set_idx * LINE_BEATS + word_idx / 2][31:0];
                // Every installed word carries the register tag copy; partial
                // refills remain controller-owned until installation or invalidation.
                always @(posedge clk) begin
                    if (n_rst && state == DCACHE_IDLE && metadata[set_idx].frames[way].state != INVALID) begin
                        assert (storage_ways[way].data_banks[word_idx % 2].storage.records.storage[set_idx * LINE_BEATS + word_idx / 2][32 +: DTAG_W] ==
                            cache[set_idx].frames[way].tag)
                        else begin
                            $fatal(1, "Packed line tags disagree");
                        end
                    end
                end
            end
        end
    end
`endif

    for (genvar set_idx = 0; set_idx < NUM_SETS; set_idx++) begin : cache_sets
        for (genvar way = 0; way < DWAYS; way++) begin : ways
            wire selected_fill = fill_complete && miss_addr.idx == DIDX_W'(set_idx) && victim_way == way_t'(way);
            wire selected_store = store_write && store_set == DIDX_W'(set_idx) && store_way == way_t'(way);
            wire selected_upgrade = upgrade_complete && miss_addr.idx == DIDX_W'(set_idx) &&
                upgrade_way == way_t'(way);
            wire selected_snoop = snoop_addr.idx == DIDX_W'(set_idx) && snoop_hit[way];
            // Snoops never share an edge with this cache's beat completions,
            // merges or grants, so their updates take effect last.
            always_ff @(posedge clk or negedge n_rst) begin : metadata_registers
                if (!n_rst) begin
                    metadata[set_idx].frames[way].state <= INVALID;
                    metadata[set_idx].frames[way].tag <= '0;
                end
                else begin
                    // Memory now holds the line, and no other cache does.
                    if (writeback_complete && wb_set == DIDX_W'(set_idx) && wb_way == way_t'(way)) begin
                        metadata[set_idx].frames[way].state <= CLEAN_STATE;
                    end

                    // A failed write-back drops the line. Memory keeps whichever
                    // beats it accepted; the next access to the line refills it.
                    if (failed_writeback && wb_set == DIDX_W'(set_idx) && wb_way == way_t'(way)) begin
                        metadata[set_idx].frames[way].state <= INVALID;
                    end

                    // A failed refill may already have replaced the low words.
                    if (failed_fill && miss_addr.idx == DIDX_W'(set_idx) && victim_way == way_t'(way)) begin
                        metadata[set_idx].frames[way].state <= INVALID;
                    end

                    // Every merge requires sole ownership, including head drains.
                    if (selected_store) begin
                        metadata[set_idx].frames[way].state <= MODIFIED;
                    end

                    // A store's line has been dropped everywhere else; a
                    // load's line is clean-exclusive only if no other cache
                    // reported it.
                    if (selected_fill && beat_high) begin
                        metadata[set_idx].frames[way].tag <= miss_addr.tag;
                        if (miss_write) begin
                            metadata[set_idx].frames[way].state <= MODIFIED;
                        end
                        else if (coherence.shared) begin
                            metadata[set_idx].frames[way].state <= SHARED;
                        end
                        else begin
                            metadata[set_idx].frames[way].state <= CLEAN_STATE;
                        end
                    end

                    // On the edge after the grant, selected_store merges a queued head.
                    // At depth zero this edge acquires the line for the held store to write in IDLE.
                    if (selected_upgrade && !QUEUED) begin
                        metadata[set_idx].frames[way].state <= OWNED_STATE;
                    end

                    if (selected_snoop && snoop_share) begin
                        metadata[set_idx].frames[way].state <= SHARED;
                    end

                    if (selected_snoop && snoop_drop) begin
                        metadata[set_idx].frames[way].state <= INVALID;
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
            dcache.flushed <= 0;
            dcache.clean_done <= 0;
        end
        else begin
            state <= next_state;
            victim_way <= next_victim_way;
            flushing <= next_flushing;
            flush_idx <= next_flush_idx;
            flush_way <= next_flush_way;
            dcache.flushed <= next_flushed;
            dcache.clean_done <= next_clean_done;
        end
    end

    // A failed demand refill raises cache_error for one cycle; active
    // qualifies it onto the held MEM access as access_fault above. A failed
    // drain refill belongs to an already completed store and is reported
    // below instead.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            cache_error <= 0;
        end
        else begin
            cache_error <= failed_fill && !draining;
        end
    end

    // Set when a head store starts its refill; cleared when that refill
    // completes or fails, the same edge that pops the head.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            draining <= 1'b0;
        end
        else if (QUEUED && capture_drain) begin
            draining <= 1'b1;
        end
        else if (drain_done || snoop_abort) begin
            draining <= 1'b0;
        end
    end

    // A failed write-back belongs to no instruction: the store that dirtied
    // the line retired earlier. Report it to the hart's error record instead.
    // A failed drain refill likewise loses a completed store and reports its
    // line. Capture the pulse and line together at completion, before the
    // outbound request advances; that request still names the failed beat.
    // The report stays high through the following rising edge for the hart
    // to sample once. Keep the address until another loss. A supplied
    // MODIFIED line that memory rejected reports the snooped line.
    logic line_lost; // A write-back, a queued store's refill or a supplied line's memory write fails this edge.
    assign line_lost = failed_writeback || (QUEUED && draining && failed_fill) || snoop_write_failed;

    always_ff @(posedge clk or negedge n_rst) begin : writeback_error_report
        if (!n_rst) begin
            dcache.writeback_failed <= 1'b0;
            dcache.writeback_failed_line <= '0;
        end
        else begin
            dcache.writeback_failed <= line_lost;
            if (snoop_write_failed) begin
                dcache.writeback_failed_line <= snoop_address_r & ~word_t'(DLINE_BYTES - 1);
            end
            else if (line_lost) begin
                dcache.writeback_failed_line <= {memory_request_r.address, 3'b0} &
                    ~word_t'(DLINE_BYTES - 1);
            end
        end
    end
`ifndef SYNTHESIS

    always @(posedge clk) if (n_rst && dcache.probe_accept) begin
        assert (!dcache.halt && !dcache.clean)
        else begin
            $fatal(1, "EX probe raised during maintenance");
        end
    end

    always @(posedge clk) if (n_rst && probe_taken) begin
        assert (state == DCACHE_IDLE || QUEUED)
        else begin
            $fatal(1, "Accepted EX probe while cache cannot advance");
        end
    end

    // The bypassed snapshot must agree with the installed line on a hit.
    always @(posedge clk) if (n_rst && cache_access) begin
        assert (metadata[addr.idx].frames[hit_way].state != INVALID &&
            cache[addr.idx].frames[hit_way].tag == addr.tag)
        else begin
            $fatal(1, "Synchronous tag snapshot lost alignment with MEM request");
        end
    end

    // A store writes only a line this cache owns alone.
    always @(posedge clk) if (n_rst && store_write) begin
        assert (metadata[store_set].frames[store_way].state == EXCLUSIVE ||
            metadata[store_set].frames[store_way].state == MODIFIED ||
            (upgrade_merge && metadata[store_set].frames[store_way].state == SHARED))
        else begin
            $fatal(1, "Store or drain merge into a line without ownership");
        end
    end

    // The bus snoops this cache only while another requester's transaction
    // owns it: never between this cache's beats, on a completion or grant
    // edge, or while a completion pulse is due to the hart.
    always @(posedge clk) if (n_rst && snoop_event) begin
        assert ((!is_writeback && !is_fill || transfer_beat == '0) && cache_bus.data_wait &&
            !upgrade_grant && !upgrade_complete && !io_complete && !cache_error && !accept_io)
        else begin
            $fatal(1, "Snoop during this cache's own bus transaction");
        end
    end

    // Every victim beat is saved before the line write-back starts.
    always @(posedge clk) if (n_rst && (state == DCACHE_WB_LOW || state == DCACHE_WB_HIGH)) begin
        assert (&victim_held)
        else begin
            $fatal(1, "Write-back started with an incomplete victim line");
        end
    end

    // An MSI cache never holds EXCLUSIVE.
    for (genvar set_idx = 0; set_idx < NUM_SETS; set_idx++) begin : protocol_checks
        for (genvar way = 0; way < DWAYS; way++) begin : ways
            always @(posedge clk) begin
                if (n_rst && COHERENCE_PROTOCOL == MSI) begin
                    assert (metadata[set_idx].frames[way].state != EXCLUSIVE)
                    else begin
                        $fatal(1, "MSI cache holds an EXCLUSIVE line in set %0d way %0d", set_idx, way);
                    end
                end
            end
        end
    end
`endif

    // Enforce dcache_if.vh: requests are naturally aligned.
    always @(posedge clk) if (n_rst && active && !dcache.halt) begin
        assert ((dcache.size != ACCESS_HALF || !dcache.address[0]) &&
            (dcache.size != ACCESS_WORD || dcache.address[1:0] == 0))
        else begin
            $fatal(1, "Misaligned D-cache access at %08x", dcache.address);
        end
    end
endmodule
`endif
