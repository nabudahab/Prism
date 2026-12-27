`ifndef BRANCH_PREDICTOR
`define BRANCH_PREDICTOR
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "pipeline_pkg.vh"
`include "frontend_pkg.vh"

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
// Record fields read by slot are in LUT RAM, in two banks by the low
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
    parameter int RAS_ENTRIES = core_uarch_pkg::RAS_ENTRIES,
    parameter bit BANKED_BTB = 1'b0,
    parameter bit CONSECUTIVE_LANES = 1'b0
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
    input  pipeline_pkg::branch_t outcome,
    input  riscv_pkg::word_t lookup_line0, // start_pc when CONSECUTIVE_LANES is set
    input  riscv_pkg::word_t lookup_line1 // next 8-byte line address when CONSECUTIVE_LANES is set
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
    localparam bit USE_BANKED_BTB = BANKED_BTB && (BUILT_LANES == 2) && (BTB_INDEX_W >= 4);
    counter_word_t table_stored_word; // the word of table_index, meaningful once written

    // Valid bits of both tables are in LUT RAM, a group of entries per
    // word. A flip-flop per group says that its word is written since the
    // reset; until then the word is read as zero. A table write therefore
    // writes the group's whole word.
    word_mask_t table_stored_mask; // the mask of table_index's group
    btb_mask_t btb_stored_mask; // the mask of the written BTB entry's group
    logic [(1 << (WORD_INDEX_W - WORD_GROUP_W))-1:0] word_group_written;
    logic [(1 << (BTB_INDEX_W - BTB_GROUP_W))-1:0] btb_group_written;

    // RAS addresses are in LUT RAM, in two banks by the low index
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
    logic [RECORDS-1:0] ras_used_ff; // record pushed or popped the RAS
    logic [RECORDS-1:0] ras_popped;
    logic [RECORDS-1:0] ras_undo_valid; // popped RAS entry's valid bit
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

    // from_head reads head directly. always_comb is sensitive to it; an assign
    // is sensitive only to the call's argument.
    always_comb begin : held_records
        held_count = from_head(next_id);
    end

    // Outcome decode (gem5 Fetch2::updateBranchPrediction).
    logic outcome_usable;
    logic squash;
    logic update;
    logic squash_taken; // gem5's actually_taken argument of squash
    logic own_recorded;
    (* max_fanout = 16 *) record_id_t own_id;
    slot_t own_slot;
    logic own_ras_used; // the record pushed or popped
    logic own_undo; // the record's own RAS operation is undone (not taken)
    distance_t younger_from; // from_head(own_id + 1)
    logic younger_exist;
    logic btb_write;

    record_id_t next_id_m1;

    assign next_id_m1 = next_id - 1'b1;
    assign outcome_usable = outcome.valid_instruction && outcome.tried_predict;
    assign squash = outcome_usable && (outcome.reason == BRANCH_UNPREDICTED ||
        outcome.reason == BRANCH_BAD_PREDICTION || outcome.reason == BRANCH_BAD_TARGET);
    assign update = outcome_usable && (outcome.reason == BRANCH_CORRECT ||
        outcome.reason == BRANCH_UNPREDICTED || outcome.reason == BRANCH_BAD_PREDICTION);
    assign squash_taken = outcome.reason != BRANCH_BAD_PREDICTION;
    assign own_recorded = outcome.predictor_id[PREDICTOR_ID_W-1];
    assign own_id = outcome.predictor_id[ID_W-1:0];
    assign own_slot = slot_of(own_id);
    assign own_undo = squash && own_recorded && !squash_taken && own_ras_used;
    assign younger_exist = own_id != next_id_m1;
    assign btb_write = squash && squash_taken && !outcome.is_return;

    // always_comb for the reason given at held_records.
    always_comb begin : younger_distance
        younger_from = from_head(own_id + 1'b1);
    end

    (* max_fanout = 16 *) record_id_t done_view; // done after this cycle's update
    logic [1:0] own_previous; // value of own_id's counter before the record's update
    logic [1:0] own_value; // and after it, with the outcome's direction

    assign done_view = update ? own_id + 1'b1 : done;
    assign own_value = saturate(own_previous, squash_taken);

    logic [RECORDS-1:0] younger; // records removed by this cycle's squash

    // Ids own_id + 1 up to next_id - 1 as slots without adding 1 to late own_id;
    // with younger_exist, equal end points mean all RECORDS slots.
    always_comb begin : classify
        slot_t last_end;
        slot_t last_end_m1;
        logic own_at_top;
        logic first_lt_end;
        logic after_first;
        logic before_end;

        last_end = slot_of(next_id);
        last_end_m1 = slot_of(next_id_m1);
        own_at_top = own_slot == slot_t'(RECORDS - 1);
        first_lt_end = (last_end != '0) && (own_at_top || own_slot < last_end_m1);
        for (int slot = 0; slot < RECORDS; slot++) begin
            after_first = own_at_top || slot_t'(slot) > own_slot;
            before_end = slot_t'(slot) < last_end;
            younger[slot] = squash && younger_exist &&
                (first_lt_end ? (after_first && before_end) : (after_first || before_end));
        end
    end

    // The records that hold counter values: held by slot, [head, next_id),
    // already committed, [head, done), and newly committed, [done, done_view).
    // Ids go up with the slot, and those that wrapped around to slots below
    // head's are the youngest.
    logic [RECORDS-1:0] held;
    logic [RECORDS-1:0] already_committed_r;
    logic [RECORDS-1:0] newly_committed;
    logic [RECORDS-1:0] wrapped_r;
    logic [RECORDS-1:0] record_dir; // MSB (direction bit) of each record's counter value

    always_comb begin : holders
        logic before_next;
        logic before_done_reg;
        logic le_own;
        logic after_done_reg;
        logic head_lt_next;
        logic done_le_own;
        logic has_new_commits;
        record_id_t done_minus1;

        head_lt_next = slot_of(head) < slot_of(next_id);
        done_minus1 = done - 1'b1;
        done_le_own = slot_of(done) <= own_slot;
        has_new_commits = update && own_id != done_minus1;
        for (int slot = 0; slot < RECORDS; slot++) begin
            before_next = slot_t'(slot) < slot_of(next_id);
            before_done_reg = slot_t'(slot) < slot_of(done);
            le_own = slot_t'(slot) <= own_slot;
            after_done_reg = !before_done_reg;
            held[slot] = next_id != head &&
                (head_lt_next ? !wrapped_r[slot] && before_next : !wrapped_r[slot] || before_next);
            // Equivalent to [done, own_id + 1) without adding 1 to own_id on the lookup path.
            newly_committed[slot] = has_new_commits &&
                (done_le_own ? after_done_reg && le_own : after_done_reg || le_own);
            record_dir[slot] = record_value[slot][1];
        end
    end

    typedef struct packed {
        logic found;
        logic [1:0] value;
    } held_counter_t;

    typedef struct packed {
        logic found;
        logic value;
    } held_dir_t;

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

    // Highest-index matching bit in a flat bit-vector (radix-4 for RECORDS=32).
    function automatic held_dir_t highest_dir(input logic [RECORDS-1:0] match, input logic [RECORDS-1:0] dirs);
        if (RECORDS == 32) begin
            logic [7:0] f1;
            logic [7:0] d1;
            logic [1:0] f2;
            logic [1:0] d2;
            held_dir_t res;

            for (int g = 0; g < 8; g++) begin
                logic [3:0] m4;
                logic [3:0] d4;

                m4 = match[4*g +: 4];
                d4 = dirs[4*g +: 4];
                f1[g] = |m4;
                d1[g] = m4[3] ? d4[3] : (m4[2] ? d4[2] : (m4[1] ? d4[1] : d4[0]));
            end
            for (int g = 0; g < 2; g++) begin
                logic [3:0] m4;
                logic [3:0] d4;

                m4 = f1[4*g +: 4];
                d4 = d1[4*g +: 4];
                f2[g] = |m4;
                d2[g] = m4[3] ? d4[3] : (m4[2] ? d4[2] : (m4[1] ? d4[1] : d4[0]));
            end
            res.found = |f2;
            res.value = f2[1] ? d2[1] : d2[0];
            return res;
        end
        else if (RECORDS == 16) begin
            logic [3:0] f1;
            logic [3:0] d1;
            held_dir_t res;

            for (int g = 0; g < 4; g++) begin
                logic [3:0] m4;
                logic [3:0] d4;

                m4 = match[4*g +: 4];
                d4 = dirs[4*g +: 4];
                f1[g] = |m4;
                d1[g] = m4[3] ? d4[3] : (m4[2] ? d4[2] : (m4[1] ? d4[1] : d4[0]));
            end
            res.found = |f1;
            res.value = f1[3] ? d1[3] : (f1[2] ? d1[2] : (f1[1] ? d1[1] : d1[0]));
            return res;
        end
        else begin
            logic [RECORDS-1:0] found;
            logic [RECORDS-1:0] dir;

            found = match;
            dir = dirs;
            for (int level = 0; level < SLOT_W; level++) begin
                for (int node = 0; node < (RECORDS >> (level + 1)); node++) begin
                    dir[node] = found[2*node+1] ? dir[2*node+1] : dir[2*node];
                    found[node] = found[2*node] || found[2*node+1];
                end
            end
            return '{found: found[0], value: dir[0]};
        end
    endfunction

    // 1-bit variant for direction lookup: splits wrapped and unwrapped slots so
    // each half reduces with a flat MSB-priority tree without wrap checks.
    function automatic held_dir_t youngest_dir(input logic [RECORDS-1:0] match, input logic [RECORDS-1:0] after_wrap,
            input logic [RECORDS-1:0] dirs);
        held_dir_t lo_res;
        held_dir_t hi_res;

        lo_res = highest_dir(match & after_wrap, dirs);
        hi_res = highest_dir(match & ~after_wrap, dirs);
        return '{found: lo_res.found || hi_res.found, value: lo_res.found ? lo_res.value : hi_res.value};
    endfunction

    // Lookups. Lane state is chained through the RAS view; the counter and
    // BTB reads are independent per lane.
    localparam bit USE_CONSEC_BTB = CONSECUTIVE_LANES && BANKED_BTB && (LANES == 2) &&
        (BTB_INDEX_W >= 4) && (PC_ZERO_BITS == 1);
    logic [LANES-1:0] lane_direction; // upper counter bit: a conditional branch is predicted taken
    logic [LANES-1:0][1:0] lane_previous; // the counter after every held record
    logic [LANES-1:0][BTB_INDEX_W-1:0] lane_btb_set;
    btb_entry_t [LANES-1:0] lane_btb;
    logic [LANES-1:0] lane_btb_valid;
    logic [LANES-1:0] lane_btb_tag_hit;
    word_t [3:0] consec_bank_pc;
    logic [3:0][1:0] consec_bank_stored;
    word_index_t [1:0] consec_word_index; // counter words of lookup_line0 and lookup_line1
    word_index_t [1:0] lookup_word_index; // the counter words read for lookups
    counter_word_t [1:0] lookup_word;
    word_mask_t [1:0] lookup_word_mask;
    btb_mask_t [1:0] lookup_btb_mask; // mask of each lane's BTB entry

    // Consecutive lanes read the words of their two lines, other lanes their own.
    always_comb begin
        lookup_word_index = consec_word_index;
        if (!USE_CONSEC_BTB) begin
            for (int lane = 0; lane < BUILT_LANES; lane++) begin
                lookup_word_index[lane] = word_index_t'(counter_index(lookup_pc[lane]) >> 2);
            end
        end
    end

    if (USE_CONSEC_BTB) begin : consec_line_tables
        logic [1:0] h0;
        logic [31:3] l0;
        logic [31:3] l1;
        word_index_t widx0;
        word_index_t widx1;
        counter_word_t cw0;
        counter_word_t cw1;
        logic cw0_valid;
        logic cw1_valid;

        assign h0 = lookup_line0[2:1];
        assign l0 = lookup_line0[31:3];
        assign l1 = lookup_line1[31:3];
        assign consec_bank_pc[0] = {(h0 != 2'd0) ? l1 : l0, 2'd0, 1'b0};
        assign consec_bank_pc[1] = {(h0 == 2'd3) ? l1 : l0, 2'd1, 1'b0};
        assign consec_bank_pc[2] = {l0, 2'd2, 1'b0};
        assign consec_bank_pc[3] = {l0, 2'd3, 1'b0};

        assign widx0 = l0[WORD_INDEX_W+2:3];
        assign widx1 = l1[WORD_INDEX_W+2:3];
        assign consec_word_index = {widx1, widx0};
        assign cw0 = lookup_word[0];
        assign cw1 = lookup_word[1];
        assign cw0_valid = word_group_written[widx0[WORD_INDEX_W-1:WORD_GROUP_W]] &&
            lookup_word_mask[0][widx0[WORD_GROUP_W-1:0]];
        assign cw1_valid = word_group_written[widx1[WORD_INDEX_W-1:WORD_GROUP_W]] &&
            lookup_word_mask[1][widx1[WORD_GROUP_W-1:0]];

        assign consec_bank_stored[0] = (h0 != 2'd0) ? (cw1[1:0] & {2{cw1_valid}}) : (cw0[1:0] & {2{cw0_valid}});
        assign consec_bank_stored[1] = (h0 == 2'd3) ? (cw1[3:2] & {2{cw1_valid}}) : (cw0[3:2] & {2{cw0_valid}});
        assign consec_bank_stored[2] = cw0[5:4] & {2{cw0_valid}};
        assign consec_bank_stored[3] = cw0[7:6] & {2{cw0_valid}};
    end
    else begin : no_consec_line_tables
        assign consec_bank_pc = '0;
        assign consec_bank_stored = '0;
        assign consec_word_index = '0;
    end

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
        held_dir_t from_old_committed;
        held_dir_t from_new_committed;
        logic old_direction;

        assign index = counter_index(lookup_pc[lane]);
        assign word_index = index[COUNTER_INDEX_W-1:2];
        assign word = lookup_word[lane];
        assign word_mask = lookup_word_mask[lane];
        assign stored = USE_CONSEC_BTB ?
            consec_bank_stored[lookup_pc[lane][2:1]] :
            (counter_of(word, index) &
                {2{word_group_written[word_index[WORD_INDEX_W-1:WORD_GROUP_W]] && word_mask[word_index[WORD_GROUP_W-1:0]]}});

        always_comb begin : search
            for (int slot = 0; slot < RECORDS; slot++) begin
                match[slot] = record_counter[slot] == index;
            end
            from_held = youngest(match & held, wrapped_r, record_value);
            from_old_committed = youngest_dir(match & already_committed_r, wrapped_r, record_dir);
            from_new_committed = youngest_dir(match & newly_committed, wrapped_r, record_dir);
            lane_previous[lane] = from_held.found ? from_held.value : stored;
            old_direction = from_old_committed.found ? from_old_committed.value : stored[1];
            lane_direction[lane] = from_new_committed.found ? from_new_committed.value : old_direction;
        end

        assign set = btb_index(lookup_pc[lane]);
        assign lane_btb_set[lane] = set;
        assign set_mask = lookup_btb_mask[lane];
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

            btb_hit = (USE_CONSEC_BTB ?
                    lane_btb_tag_hit[lane] :
                    (lane_btb_valid[lane] && lane_btb[lane].tag == btb_tag(lookup_pc[lane]))) &&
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
    word_t [1:0] bank_undo_address; // at undo_slot

    assign own_ras_used = ras_used_ff[own_slot];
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
    logic [1:0] window_value; // the trained window entry's counter, 0 without one
    counter_word_t table_word; // the word of table_index with its trained counter
    word_mask_t table_mask;

    always_comb begin : train
        record_id_t id;
        logic changes; // this entry's counter changes
        logic stopped; // an earlier entry ends the batch

        stopped = 1'b0;
        head_after = head;
        table_write = orphan_due;
        table_index = orphan_index & {COUNTER_INDEX_W{orphan_due}};
        window_value = '0;
        for (int entry = 0; entry < WINDOW; entry++) begin
            id = head + record_id_t'(entry);
            changes = window_valid[entry] && bank_changes[id[0]][entry / 2];
            if (window_valid[entry] && !stopped) begin
                head_after = id + 1'b1;
            end
            if (changes && !stopped) begin
                table_write = 1'b1;
                table_index = table_index | bank_counter[id[0]][entry / 2];
                window_value = window_value | bank_value[id[0]][entry / 2];
            end
            stopped = stopped || changes;
        end
    end

    always_comb begin : trained_word
        logic word_written;
        logic group_written;
        logic [1:0] table_value;

        group_written = word_group_written[table_index[COUNTER_INDEX_W-1:2+WORD_GROUP_W]];
        table_mask = table_stored_mask & {(1 << WORD_GROUP_W){group_written}};
        word_written = table_mask[table_index[2 +: WORD_GROUP_W]];
        table_mask[table_index[2 +: WORD_GROUP_W]] = 1'b1;
        table_word = table_stored_word & {(2*COUNTERS_PER_WORD){word_written}};
        table_value = window_value;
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
    btb_entry_t btb_write_entry;

    assign btb_write_set = btb_index(outcome.pc);
    assign btb_write_entry = '{tag: btb_tag(outcome.pc), target: outcome.target};

    if (USE_BANKED_BTB) begin : banked_btb
        // Consecutive fetch2 lanes differ by 2 or 4 bytes, so pc[2:1] (the low
        // two BTB index bits) never collide across lanes. Four 1R1W banks cut
        // BTB LUTRAM usage in half. With CONSECUTIVE_LANES each bank's address,
        // valid bit and tag compare come straight from lookup_line0/line1
        // without waiting for instruction extraction on lane 1.
        localparam int BTB_BANK_W = BTB_INDEX_W - 2;
        btb_entry_t [3:0] bank_out;
        logic [3:0] bank_tag_hit;
        logic [3:0][BTB_INDEX_W-BTB_GROUP_W-1:0] bank_group;
        btb_mask_t [3:0] bank_masks;

        lut_ram #(
            .WIDTH(1 << BTB_GROUP_W),
            .ADDRESS_WIDTH(BTB_INDEX_W - BTB_GROUP_W),
            .READ_PORTS(4)
        ) masks (
            .clk(clk),
            .write_enable(btb_write),
            .write_address(btb_write_set[BTB_INDEX_W-1:BTB_GROUP_W]),
            .write_data(btb_write_mask),
            .read_address(bank_group),
            .read_data(bank_masks)
        );

        for (genvar bank = 0; bank < 4; bank++) begin : btb_banks
            (* max_fanout = 16 *) logic [BTB_BANK_W-1:0] bank_raddr;
            logic [BTB_INDEX_W-1:0] bank_set;
            btb_mask_t bank_mask;
            logic bank_valid;

            assign bank_set = btb_index(consec_bank_pc[bank]);
            assign bank_raddr = USE_CONSEC_BTB ?
                bank_set[BTB_INDEX_W-1:2] :
                ((lane_btb_set[0][1:0] == 2'(bank)) ?
                    lane_btb_set[0][BTB_INDEX_W-1:2] : lane_btb_set[1][BTB_INDEX_W-1:2]);
            assign bank_group[bank] = bank_set[BTB_INDEX_W-1:BTB_GROUP_W];
            assign bank_mask = bank_masks[bank];
            assign bank_valid = btb_group_written[bank_set[BTB_INDEX_W-1:BTB_GROUP_W]] &&
                bank_mask[bank_set[BTB_GROUP_W-1:0]];
            assign bank_tag_hit[bank] = bank_valid && (bank_out[bank].tag == btb_tag(consec_bank_pc[bank]));

            lut_ram #(
                .WIDTH($bits(btb_entry_t)),
                .ADDRESS_WIDTH(BTB_BANK_W),
                .READ_PORTS(1)
            ) entries (
                .clk(clk),
                .write_enable(btb_write && btb_write_set[1:0] == 2'(bank)),
                .write_address(btb_write_set[BTB_INDEX_W-1:2]),
                .write_data(btb_write_entry),
                .read_address(bank_raddr),
                .read_data(bank_out[bank])
            );
        end

        for (genvar lane = 0; lane < BUILT_LANES; lane++) begin : btb_lane_mux
            assign lane_btb[lane] = bank_out[lane_btb_set[lane][1:0]];
            assign lane_btb_tag_hit[lane] = bank_tag_hit[lane_btb_set[lane][1:0]];
        end

`ifndef SYNTHESIS
        always @(posedge clk or negedge n_rst) begin
            if (n_rst && lookup_valid[0] && lookup_valid[1] &&
                    lane_btb_set[0][1:0] == lane_btb_set[1][1:0]) begin
                $fatal(1, "branch_predictor: banked BTB collision on pc %h and %h",
                    lookup_pc[0], lookup_pc[1]);
            end
            if (n_rst && USE_CONSEC_BTB) begin
                for (int lane = 0; lane < BUILT_LANES; lane++) begin
                    if (lookup_valid[lane] && consec_bank_pc[lookup_pc[lane][2:1]] !== lookup_pc[lane]) begin
                        $fatal(1, "branch_predictor: consecutive bank PC mismatch lane %0d: %h vs %h",
                            lane, consec_bank_pc[lookup_pc[lane][2:1]], lookup_pc[lane]);
                    end
                end
            end
        end
`endif
    end
    else begin : plain_btb
        for (genvar lane = 0; lane < BUILT_LANES; lane++) begin : btb_lane_read
            lut_ram #(
                .WIDTH($bits(btb_entry_t)),
                .ADDRESS_WIDTH(BTB_INDEX_W)
            ) entries (
                .clk(clk),
                .write_enable(btb_write),
                .write_address(btb_write_set),
                .write_data(btb_write_entry),
                .read_address(lane_btb_set[lane]),
                .read_data(lane_btb[lane])
            );

            assign lane_btb_tag_hit[lane] = 1'b0;
        end
    end

    always_comb begin : btb_mask_update
        btb_write_mask = btb_stored_mask &
            {(1 << BTB_GROUP_W){btb_group_written[btb_write_set[BTB_INDEX_W-1:BTB_GROUP_W]]}};
        btb_write_mask[btb_write_set[BTB_GROUP_W-1:0]] = 1'b1;
    end

    lut_ram #(
        .WIDTH(2 * COUNTERS_PER_WORD),
        .ADDRESS_WIDTH(WORD_INDEX_W),
        .READ_PORTS(3)
    ) counter_words (
        .clk(clk),
        .write_enable(table_write),
        .write_address(table_index[COUNTER_INDEX_W-1:2]),
        .write_data(table_word),
        .read_address({table_index[COUNTER_INDEX_W-1:2], lookup_word_index}),
        .read_data({table_stored_word, lookup_word})
    );

    lut_ram #(
        .WIDTH(1 << WORD_GROUP_W),
        .ADDRESS_WIDTH(WORD_INDEX_W - WORD_GROUP_W),
        .READ_PORTS(3)
    ) word_masks (
        .clk(clk),
        .write_enable(table_write),
        .write_address(table_index[COUNTER_INDEX_W-1:2+WORD_GROUP_W]),
        .write_data(table_mask),
        .read_address({table_index[COUNTER_INDEX_W-1:2+WORD_GROUP_W],
            lookup_word_index[1][WORD_INDEX_W-1:WORD_GROUP_W], lookup_word_index[0][WORD_INDEX_W-1:WORD_GROUP_W]}),
        .read_data({table_stored_mask, lookup_word_mask})
    );

    logic [1:0][BTB_INDEX_W-BTB_GROUP_W-1:0] lookup_btb_group;

    always_comb begin
        lookup_btb_group = '0;
        for (int lane = 0; lane < BUILT_LANES; lane++) begin
            lookup_btb_group[lane] = lane_btb_set[lane][BTB_INDEX_W-1:BTB_GROUP_W];
        end
    end

    lut_ram #(
        .WIDTH(1 << BTB_GROUP_W),
        .ADDRESS_WIDTH(BTB_INDEX_W - BTB_GROUP_W),
        .READ_PORTS(3)
    ) btb_masks (
        .clk(clk),
        .write_enable(btb_write),
        .write_address(btb_write_set[BTB_INDEX_W-1:BTB_GROUP_W]),
        .write_data(btb_write_mask),
        .read_address({btb_write_set[BTB_INDEX_W-1:BTB_GROUP_W], lookup_btb_group}),
        .read_data({btb_stored_mask, lookup_btb_mask})
    );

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
    (* max_fanout = 16 *) slot_t undo_slot;

    typedef struct packed {
        logic found;
        slot_t index;
        ras_index_t tos;
        logic valid;
    } lowest_res_t;

    // Lowest set bit together with its RAS tos and valid bit (radix-4 for
    // RECORDS=32), avoiding a 32:1 mux after undo_slot settles.
    function automatic lowest_res_t lowest_with_found(
        input logic [RECORDS-1:0] bits,
        input ras_index_t [RECORDS-1:0] tos_arr,
        input logic [RECORDS-1:0] val_arr
    );
        lowest_res_t res;

        if (RECORDS == 32) begin
            logic [7:0] f1;
            logic [7:0][1:0] i1;
            ras_index_t [7:0] t1;
            logic [7:0] v1;
            logic [1:0] f2;
            logic [1:0][3:0] i2;
            ras_index_t [1:0] t2;
            logic [1:0] v2;

            for (int g = 0; g < 8; g++) begin
                logic [3:0] b4;

                b4 = bits[4*g +: 4];
                f1[g] = |b4;
                if (b4[0]) begin
                    i1[g] = 2'd0;
                    t1[g] = tos_arr[4*g + 0];
                    v1[g] = val_arr[4*g + 0];
                end
                else if (b4[1]) begin
                    i1[g] = 2'd1;
                    t1[g] = tos_arr[4*g + 1];
                    v1[g] = val_arr[4*g + 1];
                end
                else if (b4[2]) begin
                    i1[g] = 2'd2;
                    t1[g] = tos_arr[4*g + 2];
                    v1[g] = val_arr[4*g + 2];
                end
                else begin
                    i1[g] = 2'd3;
                    t1[g] = tos_arr[4*g + 3];
                    v1[g] = val_arr[4*g + 3];
                end
            end
            for (int g = 0; g < 2; g++) begin
                logic [3:0] b4;

                b4 = f1[4*g +: 4];
                f2[g] = |b4;
                if (b4[0]) begin
                    i2[g] = {2'd0, i1[4*g + 0]};
                    t2[g] = t1[4*g + 0];
                    v2[g] = v1[4*g + 0];
                end
                else if (b4[1]) begin
                    i2[g] = {2'd1, i1[4*g + 1]};
                    t2[g] = t1[4*g + 1];
                    v2[g] = v1[4*g + 1];
                end
                else if (b4[2]) begin
                    i2[g] = {2'd2, i1[4*g + 2]};
                    t2[g] = t1[4*g + 2];
                    v2[g] = v1[4*g + 2];
                end
                else begin
                    i2[g] = {2'd3, i1[4*g + 3]};
                    t2[g] = t1[4*g + 3];
                    v2[g] = v1[4*g + 3];
                end
            end
            res.found = f2[0] || f2[1];
            res.index = f2[0] ? {1'b0, i2[0]} : {1'b1, i2[1]};
            res.tos = f2[0] ? t2[0] : t2[1];
            res.valid = f2[0] ? v2[0] : v2[1];
            return res;
        end
        else if (RECORDS == 16) begin
            logic [3:0] f1;
            logic [3:0][1:0] i1;
            ras_index_t [3:0] t1;
            logic [3:0] v1;

            for (int g = 0; g < 4; g++) begin
                logic [3:0] b4;

                b4 = bits[4*g +: 4];
                f1[g] = |b4;
                if (b4[0]) begin
                    i1[g] = 2'd0;
                    t1[g] = tos_arr[4*g + 0];
                    v1[g] = val_arr[4*g + 0];
                end
                else if (b4[1]) begin
                    i1[g] = 2'd1;
                    t1[g] = tos_arr[4*g + 1];
                    v1[g] = val_arr[4*g + 1];
                end
                else if (b4[2]) begin
                    i1[g] = 2'd2;
                    t1[g] = tos_arr[4*g + 2];
                    v1[g] = val_arr[4*g + 2];
                end
                else begin
                    i1[g] = 2'd3;
                    t1[g] = tos_arr[4*g + 3];
                    v1[g] = val_arr[4*g + 3];
                end
            end
            res.found = |f1;
            if (f1[0]) begin
                res.index = {2'd0, i1[0]};
                res.tos = t1[0];
                res.valid = v1[0];
            end
            else if (f1[1]) begin
                res.index = {2'd1, i1[1]};
                res.tos = t1[1];
                res.valid = v1[1];
            end
            else if (f1[2]) begin
                res.index = {2'd2, i1[2]};
                res.tos = t1[2];
                res.valid = v1[2];
            end
            else begin
                res.index = {2'd3, i1[3]};
                res.tos = t1[3];
                res.valid = v1[3];
            end
            return res;
        end
        else begin
            logic [RECORDS-1:0] found; // per node of the level: a bit is set below it
            slot_t [RECORDS-1:0] index; // and the lowest one's index in the node
            ras_index_t [RECORDS-1:0] tos;
            logic [RECORDS-1:0] val;

            found = bits;
            index = '0;
            tos = tos_arr;
            val = val_arr;
            for (int level = 0; level < SLOT_W; level++) begin
                for (int node = 0; node < (RECORDS >> (level + 1)); node++) begin
                    index[node] = found[2*node] ? index[2*node] : index[2*node+1];
                    index[node][level] = !found[2*node];
                    tos[node] = found[2*node] ? tos[2*node] : tos[2*node+1];
                    val[node] = found[2*node] ? val[2*node] : val[2*node+1];
                    found[node] = found[2*node] || found[2*node+1];
                end
            end
            res.found = found[0];
            res.index = index[0];
            res.tos = tos[0];
            res.valid = val[0];
            return res;
        end
    endfunction

    (* max_fanout = 16 *) ras_index_t undo_tos;
    logic undo_entry_valid;
    ras_undo_t undo_state;

    always_comb begin : find_undo
        logic [RECORDS-1:0] from_start;
        lowest_res_t from_res;
        lowest_res_t all_res;
        logic own_not_taken;

        own_not_taken = squash && own_recorded && !squash_taken;
        for (int slot = 0; slot < RECORDS; slot++) begin
            // Per-slot check avoids a 32:1 mux on ras_popped[own_slot].
            undo_candidates[slot] = undo_pending[slot] ||
                (ras_popped[slot] && (younger[slot] || (own_not_taken && slot_t'(slot) == own_slot)));
        end
        undo_from = squash ? own_slot : undo_start;
        // The oldest candidate is the first one from undo_from upward, else
        // the first one from slot zero.
        for (int slot = 0; slot < RECORDS; slot++) begin
            from_start[slot] = undo_candidates[slot] && slot_t'(slot) >= undo_from;
        end
        from_res = lowest_with_found(from_start, ras_before, ras_undo_valid);
        all_res = lowest_with_found(undo_candidates, ras_before, ras_undo_valid);
        undo_step = all_res.found;
        undo_slot = from_res.found ? from_res.index : all_res.index;
        undo_tos = from_res.found ? from_res.tos : all_res.tos;
        undo_entry_valid = from_res.found ? from_res.valid : all_res.valid;
    end

    assign undo_backlog = undo_step;

    assign undo_state = '{
        tos: undo_tos,
        entry: '{valid: undo_entry_valid, address: bank_undo_address[undo_slot[0]]}
    };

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
    logic [LANES-1:0][1:0] lane_call_bank; // call on lane targets bank, independent of predict_taken
    logic [1:0] bank_pushed; // a push writes the bank, if the group is sent
    (* max_fanout = 16 *) logic [1:0] ras_bank_we;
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
                lane_call_bank[lane][bank] = calls[lane] && lane_push_index[lane][0] == 1'(bank);
                if (lane_call_bank[lane][bank]) begin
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
        for (int bank = 0; bank < 2; bank++) begin
            if (LANES == 2) begin
                ras_bank_we[bank] = allocate_enable &&
                    ((allocate_if_sent[0] && lane_call_bank[0][bank]) ||
                     (allocate_if_sent[1] && lane_call_bank[1][bank]));
            end
            else begin
                ras_bank_we[bank] = allocate_enable && bank_pushed[bank];
            end
        end
        for (int entry = 0; entry < RAS_ENTRIES; entry++) begin
            entry_restored[entry] = undo_step && undo_state.tos == ras_index_t'(entry);
        end
    end

    for (genvar bank = 0; bank < 2; bank++) begin : ras_banks
        ras_index_t read_index;
        word_t pushed_address;
        word_t restored_address;

        assign read_index = ras_top[0] == 1'(bank) ? ras_top : ras_below;
        assign ras_bank_address[bank] = ras_restored[read_index] ? restored_address : pushed_address;

        lut_ram #(
            .WIDTH(32),
            .ADDRESS_WIDTH(RAS_BANK_W)
        ) pushed (
            .clk(clk),
            .write_enable(ras_bank_we[bank]),
            .write_address(bank_push_index[bank]),
            .write_data(bank_push_address[bank]),
            .read_address(ras_bank_index_t'(read_index >> 1)),
            .read_data(pushed_address)
        );

        lut_ram #(
            .WIDTH(32),
            .ADDRESS_WIDTH(RAS_BANK_W)
        ) restored (
            .clk(clk),
            .write_enable(undo_step && undo_state.tos[0] == 1'(bank)),
            .write_address(ras_bank_index_t'(undo_state.tos >> 1)),
            .write_data(undo_state.entry.address),
            .read_address(ras_bank_index_t'(read_index >> 1)),
            .read_data(restored_address)
        );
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
    // Precompute per-lane RAS push hits independent of late allocate_if_sent
    // so predict_taken[0] enters undo_pending through one final LUT.
    logic [LANES-1:0][RECORDS-1:0] push_hit_slot;
    logic [RECORDS-1:0] undo_held; // still pending after the undo step
    logic [RECORDS-1:0] undo_superseded; // settled by a push, if the group is sent

    always_comb begin : step_mask
        for (int lane = 0; lane < LANES; lane++) begin
            for (int slot = 0; slot < RECORDS; slot++) begin
                push_hit_slot[lane][slot] = calls[lane] && lane_push_index[lane] == ras_before[slot];
            end
        end
        for (int slot = 0; slot < RECORDS; slot++) begin
            logic sup;

            undo_held[slot] = undo_candidates[slot] && ras_before[slot] != undo_state.tos;
            sup = 1'b0;
            for (int lane = 0; lane < LANES; lane++) begin
                sup = sup || (allocate_if_sent[lane] && push_hit_slot[lane][slot]);
            end
            undo_superseded[slot] = sup;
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
        localparam int COPY_READS = 4; // the most readers of one lut_ram
        logic [1:0] written_value; // the counter after the record's update
        logic written_change; // that differs from the counter before it
        bank_slot_t [WINDOW_PORTS-1:0] window_slot;
        logic squash_write; // no record is written in a cycle that squashes
        bank_slot_t write_slot;
        bank_slot_t window_base;
        word_t new_undo_address;

        assign squash_write = squash && own_recorded && own_id[0] == 1'(bank);
        assign write_slot = squash ? bank_slot(own_id) : bank_slot(bank_id[bank]);
        assign window_base = bank_slot(bank == 0 ? head + 1'b1 : head);
        assign new_undo_address = lane_popped[bank_lane[bank]].address;

        assign written_value = squash ? own_value : bank_new_value[bank];
        assign written_change = squash ? own_value != own_previous :
            bank_new_value[bank] != bank_new_previous[bank];

        // The counter before the record's update.
        lut_ram #(
            .WIDTH(2),
            .ADDRESS_WIDTH(BANK_W)
        ) previous (
            .clk(clk),
            .write_enable(bank_write[bank]),
            .write_address(bank_slot(bank_id[bank])),
            .write_data(bank_new_previous[bank]),
            .read_address(bank_slot(own_id)),
            .read_data(bank_previous[bank])
        );

        lut_ram #(
            .WIDTH(32),
            .ADDRESS_WIDTH(BANK_W)
        ) undo_states (
            .clk(clk),
            .write_enable(bank_write[bank]),
            .write_address(bank_slot(bank_id[bank])),
            .write_data(new_undo_address),
            .read_address(bank_slot(record_id_t'(undo_slot))),
            .read_data(bank_undo_address[bank])
        );

        for (genvar port = 0; port < WINDOW_PORTS; port++) begin : window_reads
            assign window_slot[port] = window_base + bank_slot_t'(port);
        end

        for (genvar first = 0; first < WINDOW_PORTS; first += COPY_READS) begin : window_copy
            localparam int PORTS = WINDOW_PORTS - first < COPY_READS ? WINDOW_PORTS - first : COPY_READS;

            lut_ram #(
                .WIDTH(COUNTER_INDEX_W),
                .ADDRESS_WIDTH(BANK_W),
                .READ_PORTS(PORTS)
            ) counters (
                .clk(clk),
                .write_enable(bank_write[bank]),
                .write_address(bank_slot(bank_id[bank])),
                .write_data(bank_new_counter[bank]),
                .read_address(window_slot[first +: PORTS]),
                .read_data(bank_counter[bank][first +: PORTS])
            );

            lut_ram #(
                .WIDTH(2),
                .ADDRESS_WIDTH(BANK_W),
                .READ_PORTS(PORTS)
            ) values (
                .clk(clk),
                .write_enable(squash ? squash_write : bank_write[bank]),
                .write_address(write_slot),
                .write_data(written_value),
                .read_address(window_slot[first +: PORTS]),
                .read_data(bank_value[bank][first +: PORTS])
            );

            lut_ram #(
                .WIDTH(1),
                .ADDRESS_WIDTH(BANK_W),
                .READ_PORTS(PORTS)
            ) changes (
                .clk(clk),
                .write_enable(squash ? squash_write : bank_write[bank]),
                .write_address(write_slot),
                .write_data(written_change),
                .read_address(window_slot[first +: PORTS]),
                .read_data(bank_changes[bank][first +: PORTS])
            );
        end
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
            already_committed_r <= '0;
            wrapped_r <= '0;
            next_id <= '0;
            record_counter <= '0;
            record_value <= '0;
            ras_used_ff <= '0;
            ras_popped <= '0;
            ras_undo_valid <= '0;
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
            for (int slot = 0; slot < RECORDS; slot++) begin
                logic next_wrap;
                logic next_before_done;
                logic next_head_lt_done;

                next_wrap = slot_t'(slot) < slot_of(head_after);
                next_before_done = slot_t'(slot) < slot_of(done_view);
                next_head_lt_done = slot_of(head_after) < slot_of(done_view);
                wrapped_r[slot] <= next_wrap;
                already_committed_r[slot] <= (done_view != head_after) &&
                    (next_head_lt_done ? (!next_wrap && next_before_done) : (!next_wrap || next_before_done));
            end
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
                    ras_used_ff[slot_of(bank_id[bank])] <= lookup_flags[bank_lane[bank]].is_call ||
                        lookup_flags[bank_lane[bank]].is_return;
                    ras_popped[slot_of(bank_id[bank])] <= !lookup_flags[bank_lane[bank]].is_call &&
                        lookup_flags[bank_lane[bank]].is_return;
                    ras_undo_valid[slot_of(bank_id[bank])] <= lane_popped[bank_lane[bank]].valid;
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
