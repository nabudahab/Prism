`ifndef BRANCH_PREDICTOR
`define BRANCH_PREDICTOR
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "pipeline_pkg.vh"
`include "frontend_pkg.vh"
`include "lut_ram.sv"

// Fetch2's branch predictor, a twin of gem5's BPredUnit configured with
// LocalBP, SimpleBTB, ReturnAddrStack and no indirect predictor
// (src/cpu/pred/bpred_unit.cc, 2bit_local.cc, simple_btb.cc, ras.cc):
// - BP_COUNTERS two-bit counters indexed by pc[log2(BP_COUNTERS)-1:0], reset
//   to 0; the upper bit predicts a conditional branch taken. Every committed
//   record trains its counter, unconditional ones included.
// - BTB_ENTRIES direct-mapped entries indexed by pc[log2(BTB_ENTRIES)-1:0]
//   with the next 16 PC bits as tag. A squash with a taken outcome writes the
//   entry of every instruction except a return.
// - A circular RAS of RAS_ENTRIES entries. A call pushes pc + size at
//   prediction; a return that is not a call pops, and a non-null entry gives
//   its target. After a null one the BTB gives the target, if it hits.
// PC bits that alignment keeps zero select no storage, so the tables hold
// BP_COUNTERS >> PC_ZERO_BITS counters and BTB_ENTRIES >> PC_ZERO_BITS
// entries with gem5's indexing.
//
// Parameters (RTL only): RECORDS prediction records (gem5's predHist), a
// power of two below 64; COMMIT_WINDOW committed records that can leave them
// per cycle. The table geometries default to the package's.
//
// Lookups: lane k holds the k-th instruction fetch2 extracts this cycle, lane
// 0 oldest, with its control flags. The lanes of a cycle are consecutive
// instructions, so each trains a counter of its own. Results are
// combinational. Lane k sees the RAS after the push or pop of every lower lane
// with lookup_valid, as gem5 predicts the instructions one after another.
// allocate_if_sent marks the lanes fetch2 delivers if decode can take its
// group, and allocate_enable (late in the cycle) says that decode can: each
// allocated lane then records the prediction and applies its RAS operation at
// the clock edge. Everything the lanes write is computed as if the group is
// sent; allocate_enable only selects it or enables the write. A lane may be
// allocated only with every lower lookup_valid lane. No lane is allocated in a
// cycle whose outcome squashes: fetch2 empties its input on every stream
// change.
//
// Records form a FIFO by id: [head, done) are committed and wait to leave
// for the counter table, [done, next_id) are live. predict_id is
// {recorded, id}. While RECORDS records are held, or the slot of the next id
// still waits for a RAS undo step, a prediction stands without a record:
// predict_id is then {0, previous id}, so its outcome still squashes and
// commits by age, and an outcome for it trains its counter from the
// outcome's pc only after the older records have left (one such outcome is
// held at a time). gem5 trains it at once, so a lookup in the meantime can
// read the older counter: a one-branch loop behind RECORDS never-taken
// branches is looked up again two cycles after its first taken outcome, and
// those records take RECORDS / COMMIT_WINDOW cycles to leave.
// gem5 bounds no record count: a correctly predicted fall-through branch gets
// no outcome and stays until a younger branch's outcome commits it.
//
// Record fields read by slot are in distributed RAM, in two banks by the low
// id bit, so a group's two consecutive records write one slot of each bank;
// the fields that every slot compares at once are in flip-flops.
//
// Outcomes arrive on outcome (execute's branch record after BRANCH_DELAY
// registers, gem5 Fetch2::updateBranchPrediction), and only for
// tried_predict instructions:
//   CORRECT:        update(id)
//   UNPREDICTED:    squash(id, taken), update(id)
//   BAD_PREDICTION: squash(id, not taken), update(id)
//   BAD_TARGET:     squash(id, taken)
// squash removes every younger record and undoes their RAS operations
// youngest first, then undoes the record's own RAS operation when the
// outcome is not taken; the next id restarts after the record. The record
// keeps its outcome for training, and a taken outcome writes the BTB. update
// commits every record up to id, oldest first.
//
// Counter training: gem5 trains every record that an outcome commits before
// the cycle's lookups. Each record here keeps the value that its update gives
// its counter, computed at allocation from the youngest older record of the
// same counter, or from the table. A lookup takes the value of the youngest
// committed record of its counter, this cycle's commits included, and the
// table's when no record holds one, so it sees every update gem5 has applied
// however many records one outcome commits. Committed records leave the FIFO
// in order, up to COMMIT_WINDOW per cycle and at most one that changes its
// counter; the value of that one is written to the table.
//
// RAS undo: a squash sets the top-of-stack index in its cycle. gem5 restores
// every undone pop's entry, youngest first, so each entry ends with the value
// saved by the oldest undone pop of it. Here the undone pops restore one per
// cycle from the squash cycle on, oldest first, and each step cancels the
// younger restores of the same entry; undo_backlog is high while a step is
// due, and a return that reads an entry before its step predicts from the
// value the wrong path left there. The first lookup after a squash comes two
// cycles later at the earliest (a 32-bit target that straddles its line and a
// blocked decode postpone it), so a squash that undoes at most two pops is
// exact, and the oldest removed slots, which the next predictions reuse, are
// freed first.
//
// history_inexact is set by an unrecorded prediction, a dropped training
// outcome or a squash while undo steps are pending, and holds until reset:
// from then on counters and RAS contents can differ from gem5. Until it rises
// or a return reads an entry before its undo step, every prediction is gem5's.
// undo_backlog and history_inexact drive nothing; they let a comparison with
// the gem5 reference model classify differences.
//
// n_rst is asynchronous and active low; after it every counter reads 0 and
// the BTB, the RAS and the records are empty.
module branch_predictor #(
    parameter int RECORDS = 32,
    parameter int COMMIT_WINDOW = 2,
    parameter int BP_COUNTERS = core_uarch_pkg::BP_COUNTERS,
    parameter int BTB_ENTRIES = core_uarch_pkg::BTB_ENTRIES,
    parameter int RAS_ENTRIES = core_uarch_pkg::RAS_ENTRIES
) (
    input  logic clk,
    input  logic n_rst,
    input  logic [core_uarch_pkg::DECODE_WIDTH-1:0] lookup_valid, // lane holds a predicted instruction
    input  riscv_pkg::word_t [core_uarch_pkg::DECODE_WIDTH-1:0] lookup_pc,
    input  riscv_pkg::word_t [core_uarch_pkg::DECODE_WIDTH-1:0] lookup_fall_through, // pc + size
    input  frontend_pkg::control_flags_t [core_uarch_pkg::DECODE_WIDTH-1:0] lookup_flags,
    output logic [core_uarch_pkg::DECODE_WIDTH-1:0] predict_taken,
    output riscv_pkg::word_t [core_uarch_pkg::DECODE_WIDTH-1:0] predict_target, // meaningful with predict_taken
    output pipeline_pkg::predictor_id_t [core_uarch_pkg::DECODE_WIDTH-1:0] predict_id,
    input  logic [core_uarch_pkg::DECODE_WIDTH-1:0] allocate_if_sent,
    input  logic allocate_enable,
    input  pipeline_pkg::branch_t outcome
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import frontend_pkg::*;

    localparam int LANES = DECODE_WIDTH;
    localparam int LANE_INDEX_W = LANES > 1 ? $clog2(LANES) : 1;
    localparam int SLOT_W = $clog2(RECORDS);
    localparam int ID_W = PREDICTOR_ID_W - 1;
    localparam int COUNTER_INDEX_W = $clog2(BP_COUNTERS) - PC_ZERO_BITS;
    localparam int COUNTERS_PER_WORD = 4;
    localparam int COUNTER_WORDS = (BP_COUNTERS >> PC_ZERO_BITS) / COUNTERS_PER_WORD;
    localparam int BTB_SET_BITS = $clog2(BTB_ENTRIES);
    localparam int BTB_INDEX_W = BTB_SET_BITS - PC_ZERO_BITS;
    localparam int BTB_TAG_W = 16;
    // Entries whose valid bits share a word: BTB entries and counter words.
    localparam int BTB_GROUP_W = BTB_INDEX_W > 6 ? BTB_INDEX_W - 5 : 1;
    localparam int WORD_INDEX_W = COUNTER_INDEX_W - $clog2(COUNTERS_PER_WORD);
    localparam int WORD_GROUP_W = WORD_INDEX_W > 5 ? 2 : 1;
    localparam int RAS_W = $clog2(RAS_ENTRIES);
    localparam int RAS_BANK_W = RAS_W > 1 ? RAS_W - 1 : 1;
    localparam int WINDOW = COMMIT_WINDOW;
    localparam int WINDOW_PORTS = (WINDOW + 1) / 2; // window reads per record bank
    localparam int BANK_W = SLOT_W > 1 ? SLOT_W - 1 : 1;

    // The largest tables. word_group_written has a flip-flop for every 32
    // counters of BP_COUNTERS, 2,048 at this limit. A larger BTB would have
    // tag bits above the PC.
    localparam int BP_COUNTERS_MOST = 1 << 16;
    localparam int BTB_ENTRIES_MOST = 1 << 16;
    localparam int RAS_ENTRIES_MOST = 256;

    if (!in_range(BP_COUNTERS, 32, BP_COUNTERS_MOST) || (BP_COUNTERS & (BP_COUNTERS - 1)) != 0) begin : invalid_counters
        $fatal(1, "BP_COUNTERS (%0d) must be a power of two from 32 to %0d", BP_COUNTERS, BP_COUNTERS_MOST);
    end
    if (!in_range(BTB_ENTRIES, 8, BTB_ENTRIES_MOST) || (BTB_ENTRIES & (BTB_ENTRIES - 1)) != 0) begin : invalid_btb
        $fatal(1, "BTB_ENTRIES (%0d) must be a power of two from 8 to %0d", BTB_ENTRIES, BTB_ENTRIES_MOST);
    end
    if (!in_range(RAS_ENTRIES, 2, RAS_ENTRIES_MOST) || (RAS_ENTRIES & (RAS_ENTRIES - 1)) != 0) begin : invalid_ras
        $fatal(1, "RAS_ENTRIES (%0d) must be a power of two from 2 to %0d", RAS_ENTRIES, RAS_ENTRIES_MOST);
    end
    // An id is compared by its distance from head, which stays below
    // 2 * RECORDS for every id an outcome can name.
    if (RECORDS < 2 || (RECORDS & (RECORDS - 1)) != 0 || RECORDS >= (1 << (ID_W - 1))) begin : invalid_records
        $fatal(1, "RECORDS (%0d) must be a power of two from 2 to %0d", RECORDS, 1 << (ID_W - 2));
    end
    // A third lane could pop two entries below the top.
    if (LANES < 1 || LANES > 2) begin : invalid_lanes
        $fatal(1, "DECODE_WIDTH (%0d) must be 1 or 2", LANES);
    end
    // An illegal width generates no lane, so the check above is the first message.
    localparam int BUILT_LANES = in_range(LANES, 1, 2) ? LANES : 0;
    if (WINDOW < 1 || WINDOW > RECORDS) begin : invalid_window
        $fatal(1, "COMMIT_WINDOW (%0d) must be from 1 to RECORDS (%0d)", WINDOW, RECORDS);
    end

    typedef logic [ID_W-1:0] record_id_t;
    typedef logic [SLOT_W-1:0] slot_t;
    typedef logic [SLOT_W:0] distance_t;
    typedef logic [BANK_W-1:0] bank_slot_t;
    typedef logic [RAS_W-1:0] ras_index_t;
    typedef logic [RAS_BANK_W-1:0] ras_bank_index_t;
    typedef logic [COUNTER_INDEX_W-1:0] counter_index_t;
    typedef logic [2*COUNTERS_PER_WORD-1:0] counter_word_t;
    typedef logic [WORD_INDEX_W-1:0] word_index_t;
    typedef logic [(1 << WORD_GROUP_W)-1:0] word_mask_t; // valid bits of a group of counter words
    typedef logic [(1 << BTB_GROUP_W)-1:0] btb_mask_t;

    // A RAS entry; null entries (valid low) give no target.
    typedef struct packed {
        logic valid;
        word_t address;
    } ras_entry_t;

    typedef struct packed {
        logic [BTB_TAG_W-1:0] tag;
        word_t target;
    } btb_entry_t;

    function automatic counter_index_t counter_index(input word_t pc);
        return pc[COUNTER_INDEX_W+PC_ZERO_BITS-1:PC_ZERO_BITS];
    endfunction

    function automatic logic [BTB_INDEX_W-1:0] btb_index(input word_t pc);
        return pc[BTB_INDEX_W+PC_ZERO_BITS-1:PC_ZERO_BITS];
    endfunction

    function automatic logic [BTB_TAG_W-1:0] btb_tag(input word_t pc);
        return BTB_TAG_W'(pc >> BTB_SET_BITS);
    endfunction

    function automatic logic [1:0] saturate(input logic [1:0] counter, input logic taken);
        if (taken) begin
            return counter == 2'd3 ? 2'd3 : counter + 2'd1;
        end
        else begin
            return counter == 2'd0 ? 2'd0 : counter - 2'd1;
        end
    endfunction

    function automatic logic [1:0] counter_of(input counter_word_t word, input counter_index_t index);
        return word[2*index[1:0] +: 2];
    endfunction

    function automatic slot_t slot_of(input record_id_t id);
        return slot_t'(id);
    endfunction

    // Counters: words of four, with a valid bit per word standing for the
    // reset value 0, so the table itself needs no reset. One word is written
    // per cycle. Each lookup lane has a read port and the table's update one.
    (* ram_style = "distributed" *) counter_word_t counter_words [COUNTER_WORDS];
    (* ram_style = "distributed" *) btb_entry_t btb [1 << BTB_INDEX_W];

    // Valid bits of both tables are in distributed RAM, a group of entries per
    // word. A flip-flop per group says that its word is written since the
    // reset; until then the word is read as zero. A table write therefore
    // writes the group's whole word.
    (* ram_style = "distributed" *) word_mask_t word_masks [1 << (WORD_INDEX_W - WORD_GROUP_W)];
    (* ram_style = "distributed" *) btb_mask_t btb_masks [1 << (BTB_INDEX_W - BTB_GROUP_W)];
    logic [(1 << (WORD_INDEX_W - WORD_GROUP_W))-1:0] word_group_written;
    logic [(1 << (BTB_INDEX_W - BTB_GROUP_W))-1:0] btb_group_written;

    // RAS addresses are in distributed RAM, in two banks by the low index
    // bit. A cycle can push two consecutive entries, one per bank, and
    // restore a third entry of either bank, so pushes and restores write
    // separate memories and ras_restored says which one holds an entry.
    logic [RAS_ENTRIES-1:0] ras_valid; // low: a null entry
    logic [RAS_ENTRIES-1:0] ras_restored;
    ras_index_t ras_top; // gem5 tos: the entry a pop reads
    word_t [1:0] ras_bank_address; // of the one of ras_top and ras_top - 1 in the bank
    ras_index_t ras_below; // ras_top - 1
    ras_entry_t ras_top_entry;
    ras_entry_t ras_below_entry;

    assign ras_below = ras_top - 1'b1;
    assign ras_top_entry = '{valid: ras_valid[ras_top], address: ras_bank_address[ras_top[0]]};
    assign ras_below_entry = '{valid: ras_valid[ras_below], address: ras_bank_address[ras_below[0]]};

    // The RAS state a removed pop restores.
    typedef struct packed {
        ras_index_t tos; // when the record was predicted
        ras_entry_t entry; // the entry a pop read
    } ras_undo_t;

    function automatic bank_slot_t bank_slot(input record_id_t id);
        return bank_slot_t'(slot_of(id) >> 1);
    endfunction

    // Record FIFO; the slot of id is id mod RECORDS, in bank id[0] of the
    // record_banks memories (counter index and values, RAS undo state).
    record_id_t head; // oldest record held
    record_id_t done; // records before done are committed
    record_id_t next_id; // id the next record takes
    counter_index_t [RECORDS-1:0] record_counter; // the counter the record trains
    logic [RECORDS-1:0][1:0] record_value; // its value after the record's update
    logic [RECORDS-1:0] ras_popped;
    ras_index_t [RECORDS-1:0] ras_before; // tos when the record was predicted
    logic [RECORDS-1:0] undo_pending; // removed pop whose RAS entry is not restored yet
    slot_t undo_start; // slot of the last squashing record

    // Training outcome of an unrecorded prediction: trains orphan_index once
    // every record before orphan_before has left.
    logic orphan_pending;
    counter_index_t orphan_index;
    logic orphan_taken;
    record_id_t orphan_before;

    logic history_inexact;
    logic undo_backlog;

    // Distance of id from head; below 2 * RECORDS for every id in use, and
    // large for the id before head that an unrecorded prediction names.
    function automatic distance_t from_head(input record_id_t id);
        record_id_t difference;

        difference = id - head;
        return difference[SLOT_W:0];
    endfunction

    distance_t held_count; // records in [head, next_id)

    assign held_count = from_head(next_id);

    // Outcome decode (gem5 Fetch2::updateBranchPrediction).
    logic outcome_usable;
    logic squash;
    logic update;
    logic squash_taken; // gem5's actually_taken argument of squash
    logic own_recorded;
    record_id_t own_id;
    slot_t own_slot;
    logic own_ras_used; // the record pushed or popped
    logic own_undo; // the record's own RAS operation is undone (not taken)
    distance_t younger_from; // from_head(own_id + 1)
    logic younger_exist;
    logic btb_write;

    assign outcome_usable = outcome.valid_instruction && outcome.tried_predict;
    assign squash = outcome_usable && (outcome.reason == BRANCH_UNPREDICTED ||
        outcome.reason == BRANCH_BAD_PREDICTION || outcome.reason == BRANCH_BAD_TARGET);
    assign update = outcome_usable && (outcome.reason == BRANCH_CORRECT ||
        outcome.reason == BRANCH_UNPREDICTED || outcome.reason == BRANCH_BAD_PREDICTION);
    assign squash_taken = outcome.reason != BRANCH_BAD_PREDICTION;
    assign own_recorded = outcome.predictor_id[PREDICTOR_ID_W-1];
    assign own_id = outcome.predictor_id[ID_W-1:0];
    assign own_slot = slot_of(own_id);
    assign younger_from = from_head(own_id + 1'b1);
    assign own_undo = squash && own_recorded && !squash_taken && own_ras_used;
    assign younger_exist = own_id + 1'b1 != next_id;
    assign btb_write = squash && squash_taken && !outcome.is_return;

    record_id_t done_view; // done after this cycle's update
    logic [1:0] own_previous; // value of own_id's counter before the record's update
    logic [1:0] own_value; // and after it, with the outcome's direction

    assign done_view = update ? own_id + 1'b1 : done;
    assign own_value = saturate(own_previous, squash_taken);

    logic [RECORDS-1:0] younger; // records removed by this cycle's squash

    // Ids own_id + 1 up to next_id - 1 as slots; with younger_exist, equal
    // end points mean all RECORDS slots.
    always_comb begin : classify
        slot_t first;
        slot_t last_end;
        logic after_first;
        logic before_end;

        first = slot_of(own_id + 1'b1);
        last_end = slot_of(next_id);
        for (int slot = 0; slot < RECORDS; slot++) begin
            after_first = slot_t'(slot) >= first;
            before_end = slot_t'(slot) < last_end;
            younger[slot] = squash && younger_exist &&
                (first < last_end ? after_first && before_end : after_first || before_end);
        end
    end

    // The records that hold counter values: held by slot, [head, next_id), and
    // committed, [head, done_view). Ids go up with the slot, and those that
    // wrapped around to the slots below head's are the youngest.
    logic [RECORDS-1:0] held;
    logic [RECORDS-1:0] committed;
    logic [RECORDS-1:0] wrapped;

    always_comb begin : holders
        logic before_next;
        logic before_done;

        for (int slot = 0; slot < RECORDS; slot++) begin
            wrapped[slot] = slot_t'(slot) < slot_of(head);
            before_next = slot_t'(slot) < slot_of(next_id);
            before_done = slot_t'(slot) < slot_of(done_view);
            held[slot] = next_id != head &&
                (slot_of(head) < slot_of(next_id) ? !wrapped[slot] && before_next : !wrapped[slot] || before_next);
            committed[slot] = done_view != head &&
                (slot_of(head) < slot_of(done_view) ? !wrapped[slot] && before_done : !wrapped[slot] || before_done);
        end
    end

    typedef struct packed {
        logic found;
        logic [1:0] value;
    } held_counter_t;

    // Value of the youngest matching record, from a tree of pairs. The upper
    // half of a node is younger unless only the lower half has wrapped.
    function automatic held_counter_t youngest(input logic [RECORDS-1:0] match, input logic [RECORDS-1:0] after_wrap,
            input logic [RECORDS-1:0][1:0] values);
        logic [RECORDS-1:0] found; // per node of the level: a record matches below it
        logic [RECORDS-1:0] found_wrapped; // and one that wrapped
        logic [RECORDS-1:0][1:0] value;
        logic upper;

        found = match;
        found_wrapped = match & after_wrap;
        value = values;
        for (int level = 0; level < SLOT_W; level++) begin
            for (int node = 0; node < (RECORDS >> (level + 1)); node++) begin
                upper = found_wrapped[2*node+1] || (found[2*node+1] && !found_wrapped[2*node]);
                value[node] = upper ? value[2*node+1] : value[2*node];
                found[node] = found[2*node] || found[2*node+1];
                found_wrapped[node] = found_wrapped[2*node] || found_wrapped[2*node+1];
            end
        end
        return '{found: found[0], value: value[0]};
    endfunction

    // Lookups. Lane state is chained through the RAS view; the counter and
    // BTB reads are independent per lane.
    logic [LANES-1:0] lane_direction; // upper counter bit: a conditional branch is predicted taken
    logic [LANES-1:0][1:0] lane_previous; // the counter after every held record
    btb_entry_t [LANES-1:0] lane_btb;
    logic [LANES-1:0] lane_btb_valid;
    logic room; // a record is free for next_id
    logic room_for_two; // and one for next_id + 1
    logic [LANES-1:0] lane_recorded;
    ras_index_t [LANES-1:0] lane_ras_before;
    ras_entry_t [LANES-1:0] lane_popped;

    for (genvar lane = 0; lane < BUILT_LANES; lane++) begin : lane_reads
        counter_index_t index;
        word_index_t word_index;
        logic [BTB_INDEX_W-1:0] set;
        counter_word_t word;
        word_mask_t word_mask;
        btb_mask_t set_mask;
        logic [1:0] stored; // the table's counter
        logic [RECORDS-1:0] match;
        held_counter_t from_held;
        held_counter_t from_committed;

        assign index = counter_index(lookup_pc[lane]);
        assign word_index = index[COUNTER_INDEX_W-1:2];
        assign word = counter_words[word_index];
        assign word_mask = word_masks[word_index[WORD_INDEX_W-1:WORD_GROUP_W]];
        assign stored = counter_of(word, index) &
            {2{word_group_written[word_index[WORD_INDEX_W-1:WORD_GROUP_W]] && word_mask[word_index[WORD_GROUP_W-1:0]]}};

        always_comb begin : search
            for (int slot = 0; slot < RECORDS; slot++) begin
                match[slot] = record_counter[slot] == index;
            end
            from_held = youngest(match & held, wrapped, record_value);
            from_committed = youngest(match & committed, wrapped, record_value);
            lane_previous[lane] = from_held.found ? from_held.value : stored;
            lane_direction[lane] = from_committed.found ? from_committed.value[1] : stored[1];
        end

        assign set = btb_index(lookup_pc[lane]);
        assign lane_btb[lane] = btb[set];
        assign set_mask = btb_masks[set[BTB_INDEX_W-1:BTB_GROUP_W]];
        assign lane_btb_valid[lane] = btb_group_written[set[BTB_INDEX_W-1:BTB_GROUP_W]] &&
            set_mask[set[BTB_GROUP_W-1:0]];
    end

    assign room = held_count < distance_t'(RECORDS) && !undo_pending[slot_of(next_id)];
    assign room_for_two = room && held_count + 1'b1 < distance_t'(RECORDS) &&
        !undo_pending[slot_of(next_id + 1'b1)];

    logic [LANES-1:0] calls; // the lane pushes
    logic [LANES-1:0] returns; // the lane pops
    ras_index_t [LANES-1:0] lane_push_index; // entry the lane's call writes
    ras_index_t [LANES-1:0] lane_ras_after; // tos after the lane's operation
    record_id_t [LANES-1:0] lane_next_id; // next_id after the lane's record

    // gem5 BPredUnit::predict per lane, in lane order.
    always_comb begin : lookup
        ras_index_t view_top; // tos as the lane sees it
        ras_entry_t view_entry; // its entry
        logic second; // an earlier lane takes next_id
        logic btb_hit;
        logic ras_hit;

        view_top = ras_top;
        view_entry = ras_top_entry;
        second = 1'b0;
        for (int lane = 0; lane < LANES; lane++) begin
            calls[lane] = lookup_valid[lane] && lookup_flags[lane].is_call;
            returns[lane] = lookup_valid[lane] && lookup_flags[lane].is_return && !lookup_flags[lane].is_call;
            lane_ras_before[lane] = view_top;
            lane_popped[lane] = view_entry;
            lane_push_index[lane] = view_top + 1'b1;

            btb_hit = lane_btb_valid[lane] && lane_btb[lane].tag == btb_tag(lookup_pc[lane]) &&
                (!lookup_flags[lane].conditional || lane_direction[lane]);
            ras_hit = returns[lane] && view_entry.valid;
            predict_target[lane] = lookup_fall_through[lane];
            if (ras_hit) begin
                predict_target[lane] = view_entry.address;
            end
            else if (btb_hit) begin
                predict_target[lane] = lane_btb[lane].target;
            end
            // No target provider: gem5 predicts not taken and falls through.
            predict_taken[lane] = lookup_valid[lane] && (btb_hit || ras_hit);

            // The next lane pops this lane's push, or the entry below the one
            // this lane popped.
            if (calls[lane]) begin
                view_top = lane_push_index[lane];
                view_entry = '{valid: 1'b1, address: lookup_fall_through[lane]};
            end
            else if (returns[lane]) begin
                view_top = view_top - 1'b1;
                view_entry = ras_below_entry;
            end
            lane_ras_after[lane] = view_top;

            lane_recorded[lane] = lookup_valid[lane] && (second ? room_for_two : room);
            if (second) begin
                predict_id[lane] = room_for_two ? {1'b1, next_id + 1'b1} : {1'b0, next_id};
                lane_next_id[lane] = next_id + 2'd2;
            end
            else begin
                predict_id[lane] = room ? {1'b1, next_id} : {1'b0, next_id - 1'b1};
                lane_next_id[lane] = next_id + 1'b1;
            end
            second = second || lane_recorded[lane];
        end
    end

    // Update window: the WINDOW oldest records. The committed ones leave in
    // order up to the first that changes its counter, whose value is written.
    // An orphan is trained from the table once every record before it has
    // left, and the records after it wait.
    logic orphan_due;
    logic [WINDOW-1:0] window_valid;
    record_id_t head_after; // head after this cycle's records left

    // Record bank reads: bank 0 holds the even ids, so its first window entry
    // is head or head + 1.
    counter_index_t [1:0][WINDOW_PORTS-1:0] bank_counter;
    logic [1:0][WINDOW_PORTS-1:0][1:0] bank_value;
    logic [1:0][WINDOW_PORTS-1:0] bank_changes;
    logic [1:0][1:0] bank_previous; // at own_id
    logic [1:0] bank_ras_used; // at own_id
    ras_undo_t [1:0] bank_undo; // at undo_slot

    assign own_ras_used = bank_ras_used[own_id[0]];
    assign own_previous = bank_previous[own_id[0]];
    assign orphan_due = orphan_pending && orphan_before == head;

    // An entry is valid below the first one that is done or the record a
    // pending orphan waits for.
    always_comb begin : window_select
        record_id_t id;
        logic reached;

        reached = 1'b0;
        for (int entry = 0; entry < WINDOW; entry++) begin
            id = head + record_id_t'(entry);
            reached = reached || distance_t'(id) == distance_t'(done) ||
                (orphan_pending && distance_t'(id) == distance_t'(orphan_before));
            window_valid[entry] = !reached;
        end
    end

    logic table_write;
    counter_index_t table_index;
    logic [1:0] table_value;
    counter_word_t table_word; // the word of table_index with table_value in it
    word_mask_t table_mask;

    always_comb begin : train
        record_id_t id;
        logic changes; // this entry's counter changes
        logic stopped; // an earlier entry ends the batch
        logic word_written;
        logic group_written;

        stopped = 1'b0;
        head_after = head;
        table_write = orphan_due;
        table_index = orphan_index & {COUNTER_INDEX_W{orphan_due}};
        table_value = '0;
        for (int entry = 0; entry < WINDOW; entry++) begin
            id = head + record_id_t'(entry);
            changes = window_valid[entry] && bank_changes[id[0]][entry / 2];
            if (window_valid[entry] && !stopped) begin
                head_after = id + 1'b1;
            end
            if (changes && !stopped) begin
                table_write = 1'b1;
                table_index = table_index | bank_counter[id[0]][entry / 2];
                table_value = table_value | bank_value[id[0]][entry / 2];
            end
            stopped = stopped || changes;
        end
        group_written = word_group_written[table_index[COUNTER_INDEX_W-1:2+WORD_GROUP_W]];
        table_mask = word_masks[table_index[COUNTER_INDEX_W-1:2+WORD_GROUP_W]] & {(1 << WORD_GROUP_W){group_written}};
        word_written = table_mask[table_index[2 +: WORD_GROUP_W]];
        table_mask[table_index[2 +: WORD_GROUP_W]] = 1'b1;
        table_word = counter_words[table_index[COUNTER_INDEX_W-1:2]] & {(2*COUNTERS_PER_WORD){word_written}};
        if (orphan_due) begin
            table_value = saturate(counter_of(table_word, table_index), orphan_taken);
        end
        for (int counter = 0; counter < COUNTERS_PER_WORD; counter++) begin
            if (table_index[1:0] == 2'(counter)) begin
                table_word[2*counter +: 2] = table_value;
            end
        end
    end

    logic [BTB_INDEX_W-1:0] btb_write_set;
    btb_mask_t btb_write_mask;

    assign btb_write_set = btb_index(outcome.pc);

    always_comb begin : btb_mask_update
        btb_write_mask = btb_masks[btb_write_set[BTB_INDEX_W-1:BTB_GROUP_W]] &
            {(1 << BTB_GROUP_W){btb_group_written[btb_write_set[BTB_INDEX_W-1:BTB_GROUP_W]]}};
        btb_write_mask[btb_write_set[BTB_GROUP_W-1:0]] = 1'b1;
    end

    always_ff @(posedge clk) begin : tables
        if (table_write) begin
            counter_words[table_index[COUNTER_INDEX_W-1:2]] <= table_word;
            word_masks[table_index[COUNTER_INDEX_W-1:2+WORD_GROUP_W]] <= table_mask;
        end
        if (btb_write) begin
            btb[btb_write_set] <= '{tag: btb_tag(outcome.pc), target: outcome.target};
            btb_masks[btb_write_set[BTB_INDEX_W-1:BTB_GROUP_W]] <= btb_write_mask;
        end
    end

    always_ff @(posedge clk, negedge n_rst) begin : table_groups
        if (!n_rst) begin
            word_group_written <= '0;
            btb_group_written <= '0;
        end
        else begin
            if (table_write) begin
                word_group_written[table_index[COUNTER_INDEX_W-1:2+WORD_GROUP_W]] <= 1'b1;
            end
            if (btb_write) begin
                btb_group_written[btb_write_set[BTB_INDEX_W-1:BTB_GROUP_W]] <= 1'b1;
            end
        end
    end

    // Undo step: the oldest undone pop whose RAS entry is not restored,
    // searched upward from the squashing record's slot, which is a candidate
    // only when the record's own pop is undone.
    logic [RECORDS-1:0] undo_candidates;
    slot_t undo_from;
    logic undo_step;
    slot_t undo_slot;

    // Index of the lowest set bit, from a tree of pairs; meaningless when none
    // is set.
    function automatic slot_t lowest(input logic [RECORDS-1:0] bits);
        logic [RECORDS-1:0] found; // per node of the level: a bit is set below it
        slot_t [RECORDS-1:0] index; // and the lowest one's index in the node

        found = bits;
        index = '0;
        for (int level = 0; level < SLOT_W; level++) begin
            for (int node = 0; node < (RECORDS >> (level + 1)); node++) begin
                index[node] = found[2*node] ? index[2*node] : index[2*node+1];
                index[node][level] = !found[2*node];
                found[node] = found[2*node] || found[2*node+1];
            end
        end
        return index[0];
    endfunction

    always_comb begin : find_undo
        logic [RECORDS-1:0] from_start;

        undo_candidates = undo_pending | (younger & ras_popped);
        if (own_undo && ras_popped[own_slot]) begin
            undo_candidates[own_slot] = 1'b1;
        end
        undo_from = squash ? own_slot : undo_start;
        // The oldest candidate is the first one from undo_from upward, else
        // the first one from slot zero.
        for (int slot = 0; slot < RECORDS; slot++) begin
            from_start[slot] = undo_candidates[slot] && slot_t'(slot) >= undo_from;
        end
        undo_step = undo_candidates != '0;
        undo_slot = from_start != '0 ? lowest(from_start) : lowest(undo_candidates);
    end

    assign undo_backlog = undo_step;

    ras_undo_t undo_state;

    assign undo_state = bank_undo[undo_slot[0]];

    // RAS next state: the squash's top index and the undo step's restore,
    // then the allocated lanes' pushes and pops in lane order. A squash cycle
    // allocates no lane, so the top index has three sources. The entries take
    // allocate_enable as a write enable, and a push wins over a restore of
    // the same entry. Undoing the younger operations and then the record's
    // own leaves tos where the oldest undone operation found it: the tos
    // recorded with the oldest undone record.
    //
    // A lane is allocated only with every earlier lane that looks up, so the
    // lookup's view of the RAS is the one its push and pop act on. The two
    // lanes' pushes go to different banks: a bank's write address and data do
    // not depend on which lanes are allocated.
    ras_index_t ras_top_run;
    logic [LANES-1:0] lane_pushes; // allocated calls, if the group is sent
    logic [1:0] bank_pushed; // a push writes the bank, if the group is sent
    ras_bank_index_t [1:0] bank_push_index;
    word_t [1:0] bank_push_address;
    logic [RAS_ENTRIES-1:0] entry_pushed; // a push writes the entry, if the group is sent
    logic [RAS_ENTRIES-1:0] entry_restored;

    always_comb begin : ras_update
        lane_pushes = allocate_if_sent & calls;
        ras_top_run = ras_top;
        bank_pushed = '0;
        bank_push_index = '0;
        bank_push_address = {2{lookup_fall_through[0]}};
        entry_pushed = '0;
        for (int lane = 0; lane < LANES; lane++) begin
            if (allocate_if_sent[lane]) begin
                ras_top_run = lane_ras_after[lane];
            end
            for (int bank = 0; bank < 2; bank++) begin
                if (calls[lane] && lane_push_index[lane][0] == 1'(bank)) begin
                    bank_push_index[bank] = ras_bank_index_t'(lane_push_index[lane] >> 1);
                    bank_push_address[bank] = lookup_fall_through[lane];
                end
                if (lane_pushes[lane] && lane_push_index[lane][0] == 1'(bank)) begin
                    bank_pushed[bank] = 1'b1;
                end
            end
            for (int entry = 0; entry < RAS_ENTRIES; entry++) begin
                if (lane_pushes[lane] && lane_push_index[lane] == ras_index_t'(entry)) begin
                    entry_pushed[entry] = 1'b1;
                end
            end
        end
        for (int entry = 0; entry < RAS_ENTRIES; entry++) begin
            entry_restored[entry] = undo_step && undo_state.tos == ras_index_t'(entry);
        end
    end

    for (genvar bank = 0; bank < 2; bank++) begin : ras_banks
        (* ram_style = "distributed" *) word_t pushed [1 << RAS_BANK_W];
        (* ram_style = "distributed" *) word_t restored [1 << RAS_BANK_W];
        ras_index_t read_index;

        assign read_index = ras_top[0] == 1'(bank) ? ras_top : ras_below;
        assign ras_bank_address[bank] = ras_restored[read_index] ? restored[ras_bank_index_t'(read_index >> 1)]
            : pushed[ras_bank_index_t'(read_index >> 1)];

        always_ff @(posedge clk) begin : write
            if (allocate_enable && bank_pushed[bank]) begin
                pushed[bank_push_index[bank]] <= bank_push_address[bank];
            end
            if (undo_step && undo_state.tos[0] == 1'(bank)) begin
                restored[ras_bank_index_t'(undo_state.tos >> 1)] <= undo_state.entry.address;
            end
        end
    end

    always_ff @(posedge clk, negedge n_rst) begin : ras_state
        if (!n_rst) begin
            ras_valid <= '0;
            ras_restored <= '0;
            ras_top <= '0;
        end
        else begin
            for (int entry = 0; entry < RAS_ENTRIES; entry++) begin
                ras_valid[entry] <= (allocate_enable && entry_pushed[entry]) ||
                    (entry_restored[entry] ? undo_state.entry.valid : ras_valid[entry]);
                ras_restored[entry] <= !(allocate_enable && entry_pushed[entry]) &&
                    (entry_restored[entry] || ras_restored[entry]);
            end
            if (squash) begin
                if (own_undo) begin
                    ras_top <= ras_before[own_slot];
                end
                else if (younger_exist) begin
                    ras_top <= ras_before[slot_of(own_id + 1'b1)];
                end
            end
            else if (allocate_enable) begin
                ras_top <= ras_top_run;
            end
        end
    end

    // Record state. An allocation fills a slot outside [head, next_id) with
    // no pending undo step, so it never meets a squash or a step in one slot.
    // A step also settles the younger pending restores of its entry, whose
    // values gem5 overwrites with the older one. gem5 restores every undone
    // pop before the next prediction, so a push supersedes each pending
    // restore of the entry it writes.
    logic [RECORDS-1:0] undo_held; // still pending after the undo step
    logic [RECORDS-1:0] undo_superseded; // settled by a push, if the group is sent

    always_comb begin : step_mask
        undo_superseded = '0;
        for (int slot = 0; slot < RECORDS; slot++) begin
            undo_held[slot] = undo_candidates[slot] && ras_before[slot] != undo_state.tos;
            for (int lane = 0; lane < LANES; lane++) begin
                if (lane_pushes[lane] && lane_push_index[lane] == ras_before[slot]) begin
                    undo_superseded[slot] = 1'b1;
                end
            end
        end
    end

    // The slots of next_id and next_id + 1, one in each bank. next_id takes
    // the first predicted lane and next_id + 1 the one after it.
    // The slots are written whether or not the group is sent, and only next_id
    // depends on allocate_enable: slots outside [head, next_id) are never
    // read, except those waiting for an undo step, which room and
    // room_for_two keep from being written.
    logic [1:0] bank_write;
    record_id_t [1:0] bank_id; // the id of next_id and next_id + 1 in the bank
    logic [1:0][LANE_INDEX_W-1:0] bank_lane;
    counter_index_t [1:0] bank_new_counter;
    logic [1:0][1:0] bank_new_previous;
    logic [1:0][1:0] bank_new_value;

    always_comb begin : record_write
        for (int bank = 0; bank < 2; bank++) begin
            if (next_id[0] == 1'(bank)) begin
                bank_id[bank] = next_id;
                bank_write[bank] = room;
                bank_lane[bank] = lookup_valid[0] ? '0 : LANE_INDEX_W'(LANES - 1);
            end
            else begin
                bank_id[bank] = next_id + 1'b1;
                bank_write[bank] = room_for_two;
                bank_lane[bank] = LANE_INDEX_W'(LANES - 1);
            end
            bank_new_counter[bank] = counter_index(lookup_pc[bank_lane[bank]]);
            bank_new_previous[bank] = lane_previous[bank_lane[bank]];
            bank_new_value[bank] = saturate(bank_new_previous[bank], predict_taken[bank_lane[bank]]);
        end
    end

    for (genvar bank = 0; bank < 2; bank++) begin : record_banks
        (* ram_style = "distributed" *) counter_index_t counters [1 << BANK_W];
        (* ram_style = "distributed" *) logic [1:0] previous [1 << BANK_W]; // the counter before the record's update
        (* ram_style = "distributed" *) logic [1:0] values [1 << BANK_W]; // and after it
        (* ram_style = "distributed" *) logic changes [1 << BANK_W]; // the two differ
        (* ram_style = "distributed" *) logic ras_used [1 << BANK_W];
        logic squash_write; // no record is written in a cycle that squashes
        bank_slot_t write_slot;
        bank_slot_t window_base;
        ras_undo_t new_undo;

        assign squash_write = squash && own_recorded && own_id[0] == 1'(bank);
        assign write_slot = squash ? bank_slot(own_id) : bank_slot(bank_id[bank]);
        assign window_base = bank_slot(bank == 0 ? head + 1'b1 : head);
        assign new_undo = '{tos: lane_ras_before[bank_lane[bank]], entry: lane_popped[bank_lane[bank]]};

        always_ff @(posedge clk) begin : write
            if (squash ? squash_write : bank_write[bank]) begin
                values[write_slot] <= squash ? own_value : bank_new_value[bank];
                changes[write_slot] <= squash ? own_value != own_previous :
                    bank_new_value[bank] != bank_new_previous[bank];
            end
            if (bank_write[bank]) begin
                counters[bank_slot(bank_id[bank])] <= bank_new_counter[bank];
                previous[bank_slot(bank_id[bank])] <= bank_new_previous[bank];
                ras_used[bank_slot(bank_id[bank])] <= lookup_flags[bank_lane[bank]].is_call ||
                    lookup_flags[bank_lane[bank]].is_return;
            end
        end

        // A struct in a generate loop, so it is stored through lut_ram, whose
        // header gives the reason.
        lut_ram #(
            .WIDTH($bits(ras_undo_t)),
            .ADDRESS_WIDTH(BANK_W)
        ) undo_states (
            .clk(clk),
            .write_enable(bank_write[bank]),
            .write_address(bank_slot(bank_id[bank])),
            .write_data(new_undo),
            .read_address(bank_slot(record_id_t'(undo_slot))),
            .read_data(bank_undo[bank])
        );

        for (genvar port = 0; port < WINDOW_PORTS; port++) begin : window_reads
            assign bank_counter[bank][port] = counters[window_base + bank_slot_t'(port)];
            assign bank_value[bank][port] = values[window_base + bank_slot_t'(port)];
            assign bank_changes[bank][port] = changes[window_base + bank_slot_t'(port)];
        end
        assign bank_previous[bank] = previous[bank_slot(own_id)];
        assign bank_ras_used[bank] = ras_used[bank_slot(own_id)];
    end

    logic unrecorded_allocation; // an allocated lane predicts without a record
    record_id_t sent_next_id; // next_id after a sent group

    assign unrecorded_allocation = (allocate_if_sent & ~lane_recorded) != '0;

    always_comb begin : sent_records
        sent_next_id = next_id;
        for (int lane = 0; lane < LANES; lane++) begin
            if (allocate_if_sent[lane] && lane_recorded[lane]) begin
                sent_next_id = lane_next_id[lane];
            end
        end
    end

    always_ff @(posedge clk, negedge n_rst) begin : records
        if (!n_rst) begin
            head <= '0;
            done <= '0;
            next_id <= '0;
            record_counter <= '0;
            record_value <= '0;
            ras_popped <= '0;
            ras_before <= '0;
            undo_pending <= '0;
            undo_start <= '0;
            orphan_pending <= 1'b0;
            orphan_index <= '0;
            orphan_taken <= 1'b0;
            orphan_before <= '0;
            history_inexact <= 1'b0;
        end
        else begin
            head <= head_after;
            done <= done_view;
            undo_pending <= undo_held & ~(undo_superseded & {RECORDS{allocate_enable}});
            if (squash) begin
                next_id <= own_id + 1'b1;
                undo_start <= own_slot;
                if (undo_pending != '0) begin
                    history_inexact <= 1'b1;
                end
            end
            else if (allocate_enable) begin
                next_id <= sent_next_id;
            end
            if (orphan_due) begin
                orphan_pending <= 1'b0;
            end
            if (update && !own_recorded) begin
                if (orphan_pending && !orphan_due) begin
                    history_inexact <= 1'b1;
                end
                else begin
                    orphan_pending <= 1'b1;
                    orphan_index <= counter_index(outcome.pc);
                    orphan_taken <= squash_taken;
                    orphan_before <= own_id + 1'b1;
                end
            end
            if (allocate_enable && unrecorded_allocation) begin
                history_inexact <= 1'b1;
            end
            for (int bank = 0; bank < 2; bank++) begin
                if (bank_write[bank]) begin
                    ras_popped[slot_of(bank_id[bank])] <= !lookup_flags[bank_lane[bank]].is_call &&
                        lookup_flags[bank_lane[bank]].is_return;
                    ras_before[slot_of(bank_id[bank])] <= lane_ras_before[bank_lane[bank]];
                    record_counter[slot_of(bank_id[bank])] <= bank_new_counter[bank];
                    record_value[slot_of(bank_id[bank])] <= bank_new_value[bank];
                end
            end
            if (squash && own_recorded) begin
                record_value[own_slot] <= own_value;
            end
        end
    end

`ifndef SYNTHESIS
    // The allocations of this cycle and the instruction sizes, which
    // branch_predictor_reference beside this module in a bench reads, and the
    // coverage signal commit_backlog.
    logic [LANES-1:0] allocate;
    logic [LANES-1:0] lookup_compressed;
    logic commit_backlog; // the table lacks updates that gem5 has applied; a lookup finds them in the records

    assign commit_backlog = distance_t'(head) != distance_t'(done_view) || orphan_pending;

    always_comb begin : reference_inputs
        allocate = allocate_if_sent & {LANES{allocate_enable}};
        for (int lane = 0; lane < LANES; lane++) begin
            lookup_compressed[lane] = lookup_fall_through[lane] - lookup_pc[lane] == 32'd2;
        end
    end

    always @(posedge clk) begin : checks
        if (n_rst) begin
            assert (LANES == 1 || lookup_valid != '1 ||
                counter_index(lookup_pc[0]) != counter_index(lookup_pc[LANES-1]))
            else begin
                $error("branch_predictor: the lanes' instructions at %h and %h share a counter", lookup_pc[0],
                    lookup_pc[LANES-1]);
            end
            assert (!squash || allocate == '0)
            else begin
                $error("branch_predictor: allocation in a squash cycle");
            end
            assert (!(squash || update) || younger_from <= held_count)
            else begin
                $error("branch_predictor: outcome id %0h outside the held records", own_id);
            end
            assert (!(squash && own_recorded) ||
                (from_head(own_id) >= from_head(done) && from_head(own_id) < held_count))
            else begin
                $error("branch_predictor: squash by record %0h, which is not live", own_id);
            end
        end
    end
`endif
endmodule
`endif // BRANCH_PREDICTOR
