`ifndef OPERAND_QUEUE_SV
`define OPERAND_QUEUE_SV
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"

// An in-order queue holds up to DEPTH operations until their operands arrive.
// Each waiting operand captures the result with its writer's unit and tag.
// A matching bus makes the head ready on the next cycle. STAGED_BUSES lets
// the head use registered bus data in the matching cycle. BYPASS also lets
// the head consume a matching load immediately. SPLIT_BYPASS selects between
// an owed load, whose value waits in registers for the result bus, and live
// cache data before the cache signals completion. The head takes an owed value
// also in a cycle in which bypass carries another load.
// OVERTAKE, with STAGED_BUSES, presents the oldest younger entry that has both
// operands captured in any cycle in which the head waits for a value that no
// bus or load offers. The head outputs and pop then belong to that entry, and
// the head keeps its place.
//
// With ADD_OFFSET, operand 0 supplies the base address and BYPASS must be 0.
// Staged queues add the offset after selecting the base so all entries and
// buses share one adder. Other queues add the offset on push or capture.
//
// A pop of the head frees space for a push on the same edge. An entry that
// overtook the head frees its place when the head leaves. The caller prevents overflow
// and resolves results that arrive on the push cycle, as the entry starts
// capturing on the following cycle. Flush discards all entries including a
// concurrent push. Read head_payload with head_valid and values with head_ready.
// State updates on rising clk edges. Active-low n_rst resets asynchronously.
module operand_queue #(
    parameter int DEPTH = 1,
    parameter type payload_t = logic,
    parameter bit BYPASS = 1'b0,
    parameter bit ADD_OFFSET = 1'b0,
    parameter bit STAGED_BUSES = 1'b0,
    parameter bit SPLIT_BYPASS = 1'b0,
    parameter bit OVERTAKE = 1'b0
) (
    input logic clk,
    input logic n_rst,
    input logic flush,
    input logic push,
    input payload_t push_payload,
    input execute_pkg::operand_t [1:0] push_operands,
    input riscv_pkg::word_t push_offset, // read only with ADD_OFFSET
    input pipeline_pkg::result_t [execute_pkg::BUS_COUNT-1:0] buses,
    input pipeline_pkg::result_t bypass, // read only with BYPASS
    input logic bypass_cache_valid, // read only with BYPASS && SPLIT_BYPASS
    input logic bypass_cache_live, // the load of bypass_cache_tag can deliver this cycle; read only with OVERTAKE
    input pipeline_pkg::tag_t bypass_cache_tag, // read only with BYPASS && SPLIT_BYPASS
    input riscv_pkg::word_t bypass_cache_value, // read only with BYPASS && SPLIT_BYPASS
    input riscv_pkg::word_t bypass_owed_value,
    input logic bypass_owed_valid,
    input pipeline_pkg::tag_t bypass_owed_tag,
    input logic pop, // the head fires this cycle
    output logic head_valid,
    output logic head_ready, // both head operands are captured or on bypass
    output payload_t head_payload,
    output riscv_pkg::word_t [1:0] head_values,
    output riscv_pkg::word_t [1:0] head_non_cache_values, // head values when cache bypass is not taken
    output logic [1:0] head_use_cache_bypass // high when head_values[s] takes bypass_cache_value
);
    import riscv_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int COUNT_W = $clog2(DEPTH + 1);
    localparam int INDEX_W = DEPTH > 1 ? $clog2(DEPTH) : 1;
    // Four payload rows at least: Placebo builds a smaller RAM from flip-flops.
    localparam int ROW_W = INDEX_W > 2 ? INDEX_W : 2;

    if (BYPASS && ADD_OFFSET) begin : illegal_bypass
        $fatal(1, "operand_queue: ADD_OFFSET holds sums, which bypass does not carry");
    end

    if (OVERTAKE && (!STAGED_BUSES || ADD_OFFSET)) begin : illegal_overtake
        $fatal(1, "operand_queue: OVERTAKE needs STAGED_BUSES and no ADD_OFFSET");
    end

    typedef logic [INDEX_W-1:0] index_t;

    index_t head; // the oldest entry
    index_t tail; // the entry the next push takes
    logic [COUNT_W-1:0] count; // entries from head to tail, popped overtakers included
    logic [COUNT_W-1:0] kept; // entries that stay
    logic overtakes; // the head outputs show overtaker
    logic head_leaves; // pop takes the head
    index_t overtaker;
    logic [DEPTH-1:0] spent; // popped ahead of the head
    logic [COUNT_W-1:0] passed; // entries that leave with the head: itself and the spent ones behind it
    index_t next_head;

    function automatic index_t following(input index_t index);
        return index == index_t'(DEPTH - 1) ? '0 : index + 1'b1;
    endfunction

    // push arrives last, so it selects between two counts.
    assign head_leaves = pop && !overtakes;
    assign kept = head_leaves ? count - passed : count;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            head <= '0;
            tail <= '0;
            count <= '0;
        end
        else if (flush) begin
            head <= '0;
            tail <= '0;
            count <= '0;
        end
        else begin
            if (head_leaves) begin
                head <= next_head;
            end
            if (push) begin
                tail <= following(tail);
            end
            count <= push ? kept + 1'b1 : kept;
        end
    end

    if (OVERTAKE && DEPTH > 1) begin : overtaking
        always_comb begin
            logic counting;
            passed = COUNT_W'(1);
            next_head = following(head);
            counting = 1'b1;
            for (int behind = 1; behind < DEPTH; behind++) begin
                counting = counting && COUNT_W'(behind) < count && spent[next_head];
                if (counting) begin
                    passed = passed + 1'b1;
                    next_head = following(next_head);
                end
            end
        end

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                spent <= '0;
            end
            else if (flush) begin
                spent <= '0;
            end
            else begin
                if (pop && overtakes) begin
                    spent[overtaker] <= 1'b1;
                end

                if (push) begin
                    spent[tail] <= 1'b0;
                end
            end
        end
    end
    else begin : in_order
        assign passed = COUNT_W'(1);
        assign next_head = following(head);
        assign spent = '0;
    end

    if (DEPTH == 1) begin : one_payload
        payload_t payload;

        // Load unconditionally when empty or popping so late push stays off
        // payload's clock enable; head_payload is meaningful only with head_valid.
        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                payload <= '0;
            end
            else if (count == '0 || head_leaves) begin
                payload <= push_payload;
            end
        end

        assign head_payload = payload;
    end
    else begin : payload_ring
        localparam int PAYLOAD_READS = OVERTAKE ? 2 : 1;
        logic [PAYLOAD_READS-1:0][ROW_W-1:0] payload_row; // the head's, then the overtaker's
        logic [PAYLOAD_READS-1:0][$bits(payload_t)-1:0] payload_read;

        // Entry tail is unused whenever count < DEPTH or a full queue pops, so
        // writing it without waiting for push keeps late push off the write enable.
        lut_ram #(
            .WIDTH($bits(payload_t)),
            .ADDRESS_WIDTH(ROW_W),
            .READ_PORTS(PAYLOAD_READS)
        ) payloads (
            .clk(clk),
            .write_enable(count < COUNT_W'(DEPTH) || head_leaves),
            .write_address(ROW_W'(tail)),
            .write_data(push_payload),
            .read_address(payload_row),
            .read_data(payload_read)
        );

        assign payload_row[0] = ROW_W'(head);
        if (OVERTAKE) begin : either_payload
            assign payload_row[1] = ROW_W'(overtaker);
            assign head_payload = payload_t'(payload_read[overtakes]);
        end
        else begin : head_only
            assign head_payload = payload_t'(payload_read[0]);
        end
    end

    logic [DEPTH-1:0][1:0] entry_waiting; // the operand is not captured yet
    tag_t [DEPTH-1:0][1:0] entry_tag;
    fu_index_t [DEPTH-1:0][1:0] entry_unit;
    logic [DEPTH-1:0][1:0][BUS_COUNT-1:0] entry_unit_oh; // one-hot unit for fast DEPTH==1 staged delivery
    word_t [DEPTH-1:0][1:0] entry_value;
    word_t [DEPTH-1:0] entry_offset;

    for (genvar entry = 0; entry < DEPTH; entry++) begin : entries
        logic popped;
        logic slot_free_no_pop;
        logic slot_full_head;
        // The tail slot is empty whenever count < DEPTH, or leaves on this edge
        // when full and popping, so its data/metadata registers can load the
        // incoming push operand without waiting for late push.
        logic slot_loads_push;

        assign popped = head_leaves && head == index_t'(entry);
        assign slot_free_no_pop = (tail == index_t'(entry)) && (count < COUNT_W'(DEPTH));
        assign slot_full_head = (tail == index_t'(entry)) && (count == COUNT_W'(DEPTH));
        assign slot_loads_push = slot_free_no_pop || (slot_full_head && head_leaves);

        for (genvar source = 0; source < 2; source++) begin : operands
            (* max_fanout = 16 *) logic waits; // low in an entry that holds nothing
            tag_t tag;
            (* max_fanout = 16 *) fu_index_t unit;
            logic [BUS_COUNT-1:0] unit_oh;
            word_t value;
            logic delivered; // the bus the operand waits for carries its value
            word_t bus_word; // that bus's value
            logic capturing;
            logic value_ce_no_pop;
            logic value_ce;
            word_t next_value;
            logic is_tail;
            logic waits_if_push;
            logic waits_if_nopush;

            assign delivered = STAGED_BUSES ? staged_bus_delivers(buses, unit, tag) : bus_delivers(buses, unit, tag);
            assign bus_word = bus_value(buses, unit);
            // Only a full-queue head popped for a same-cycle push needs pop to
            // suppress capturing; a non-full popped head is dead after this edge.
            assign capturing = waits && !((BYPASS || STAGED_BUSES) && slot_full_head && head_leaves);
            assign value_ce_no_pop = waits || slot_free_no_pop;
            assign value_ce = value_ce_no_pop || (slot_full_head && head_leaves);
            assign is_tail = tail == index_t'(entry);
            assign waits_if_push = !flush && !push_operands[source].ready;
            assign waits_if_nopush = !flush && !popped && !delivered && waits;

            if (ADD_OFFSET && source == 0) begin : sum
                word_t offset;

                always_ff @(posedge clk or negedge n_rst) begin
                    if (!n_rst) begin
                        offset <= '0;
                    end
                    else if (slot_loads_push) begin
                        offset <= push_offset;
                    end
                end

                assign entry_offset[entry] = offset;
                if (STAGED_BUSES) begin : store_base
                    assign next_value = capturing ? bus_word : push_operands[source].value;
                end
                else begin : shared_adder_next
                    assign next_value = (capturing ? bus_word : push_operands[source].value) +
                        (capturing ? offset : push_offset);
                end
            end
            else begin : plain
                assign next_value = capturing ? bus_word : push_operands[source].value;
            end

            always_ff @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    waits <= 1'b0;
                end
                else begin
                    waits <= (push && is_tail) ? waits_if_push : waits_if_nopush;
                end
            end

            // While an operand waits, value follows its bus; the cycle that
            // ends the wait leaves the writer's result in it. Loading the tail
            // slot unconditionally when free keeps late push off value's CE.
            always_ff @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    tag <= '0;
                    unit <= '0;
                    unit_oh <= '0;
                    value <= '0;
                end
                else begin
                    if (slot_loads_push) begin
                        tag <= push_operands[source].tag;
                        unit <= push_operands[source].unit;
                        for (int b = 0; b < BUS_COUNT; b++) begin
                            unit_oh[b] <= push_operands[source].unit == fu_index_t'(b);
                        end
                    end
                    if (value_ce) begin
                        value <= next_value;
                    end
                end
            end

            assign entry_waiting[entry][source] = waits;
            assign entry_tag[entry][source] = tag;
            assign entry_unit[entry][source] = unit;
            assign entry_unit_oh[entry][source] = unit_oh;
            assign entry_value[entry][source] = value;
        end

        if (!ADD_OFFSET) begin : no_offset
            assign entry_offset[entry] = '0;
        end
    end

    logic [1:0] head_waiting;
    word_t [1:0] held; // the head's captured operands

    assign head_waiting = entry_waiting[head];
    assign held = entry_value[head];
    assign head_valid = count != '0;

    if (OVERTAKE && DEPTH > 1) begin : overtake
        logic [1:0] offered; // a bus or a load can supply the head's operand this cycle
        logic found;

        always_comb begin
            index_t entry;
            for (int source = 0; source < 2; source++) begin
                offered[source] = staged_bus_delivers(buses, entry_unit[head][source], entry_tag[head][source]);
                if (BYPASS && SPLIT_BYPASS) begin
                    offered[source] = offered[source] ||
                        (bypass_owed_valid && bypass_owed_tag == entry_tag[head][source]) ||
                        (bypass_cache_live && bypass_cache_tag == entry_tag[head][source]);
                end
                else if (BYPASS) begin
                    offered[source] = offered[source] || (bypass.valid && bypass.tag == entry_tag[head][source]);
                end
            end

            found = 1'b0;
            overtaker = head;
            entry = head;
            for (int behind = 1; behind < DEPTH; behind++) begin
                entry = following(entry);
                if (!found && COUNT_W'(behind) < count && !spent[entry] && entry_waiting[entry] == '0) begin
                    found = 1'b1;
                    overtaker = entry;
                end
            end
        end

        assign overtakes = found && (head_waiting & ~offered) != '0;
    end
    else begin : no_overtake
        assign overtakes = 1'b0;
        assign overtaker = '0;
    end

    if (STAGED_BUSES) begin : staged_head
        logic [1:0] bus_arrives;
        logic [1:0] mem_bus_arrives;
        logic [1:0] bypass_arrives;
        logic [1:0] owed_arrives;
        logic [1:0] cache_tag_match;
        logic [1:0] arrives;
        (* keep = "true" *) logic head_ready_nocache;
        (* keep = "true" *) logic head_ready_cache;
        logic [1:0] use_bypass;
        logic [1:0] use_owed_bypass;
        (* max_fanout = 16 *) logic [1:0] use_cache_bypass;
        tag_t [1:0] wanted_tag;
        fu_index_t [1:0] wanted_unit;
        word_t [1:0] bus_head_word;
        word_t [1:0] non_bypass_values;
        (* keep = "true" *) word_t [1:0] non_cache_values;
        word_t [1:0] bypass_values;
        word_t [1:0] raw_values;

        assign wanted_tag = entry_tag[head];
        assign wanted_unit = entry_unit[head];

        always_comb begin
            for (int source = 0; source < 2; source++) begin
                bus_head_word[source] = bus_value(buses, wanted_unit[source]);
                bus_arrives[source] = head_waiting[source] &&
                    staged_bus_delivers(buses, wanted_unit[source], wanted_tag[source]);
                mem_bus_arrives[source] = buses[BUS_COUNT-1].valid && buses[BUS_COUNT-1].tag == wanted_tag[source];
                owed_arrives[source] = BYPASS && SPLIT_BYPASS && head_waiting[source] &&
                    bypass_owed_valid && (wanted_tag[source] == bypass_owed_tag);
                cache_tag_match[source] = BYPASS && SPLIT_BYPASS && head_waiting[source] &&
                    (wanted_tag[source] == bypass_cache_tag);
                bypass_arrives[source] = BYPASS && head_waiting[source] &&
                    bypass.valid && bypass.tag == wanted_tag[source];
                arrives[source] = bus_arrives[source] || bypass_arrives[source];
                // Keep live cache load data on a single final 2:1 mux whose
                // select depends only on registers and bus_r[MEM].
                non_bypass_values[source] = head_waiting[source] ? bus_head_word[source] : held[source];
                use_bypass[source] = BYPASS && head_waiting[source] &&
                    entry_unit_oh[head][source][BUS_COUNT - 1] && !mem_bus_arrives[source];
                use_owed_bypass[source] = SPLIT_BYPASS && bypass_owed_valid &&
                    wanted_tag[source] == bypass_owed_tag;
                use_cache_bypass[source] = use_bypass[source] && !use_owed_bypass[source];
                if (SPLIT_BYPASS) begin
                    bypass_values[source] = use_owed_bypass[source] ? bypass_owed_value : bypass_cache_value;
                    non_cache_values[source] = use_bypass[source] ? bypass_owed_value : non_bypass_values[source];
                    raw_values[source] = use_cache_bypass[source] ? bypass_cache_value : non_cache_values[source];
                end
                else begin
                    bypass_values[source] = bypass.value;
                    non_cache_values[source] = non_bypass_values[source];
                    raw_values[source] = use_bypass[source] ? bypass.value : non_bypass_values[source];
                end
            end
            head_ready_nocache = head_valid && (head_waiting & ~(bus_arrives | owed_arrives)) == '0;
            head_ready_cache = head_valid && (head_waiting & ~(bus_arrives | owed_arrives | cache_tag_match)) == '0;
        end

`ifndef SYNTHESIS
        always @(posedge clk or negedge n_rst) begin
            if (n_rst && SPLIT_BYPASS && BYPASS && pop && !overtakes) begin
                for (int s = 0; s < 2; s++) begin
                    if (use_bypass[s] && bypass_arrives[s] && bypass_values[s] !== bypass.value) begin
                        $fatal(1, "operand_queue: split bypass mismatch on src %0d: %h vs %h",
                            s, bypass_values[s], bypass.value);
                    end
                end
            end
            if (n_rst && SPLIT_BYPASS && BYPASS) begin
                if ((bypass_cache_valid ? head_ready_cache : head_ready_nocache) !==
                        (head_valid && (head_waiting & ~(arrives | owed_arrives)) == '0)) begin
                    $fatal(1, "operand_queue: split head_ready mismatch");
                end
            end
        end
`endif

        // For a single-entry non-bypassed staged queue (memory_waiting),
        // compare every bus in parallel against registered unit_oh and tag
        // so head_ready exits in 3 LUT levels instead of a 6-LUT serial mux+cmp.
        localparam bit FAST_SINGLE_STAGED = (DEPTH == 1) && !BYPASS && (BUS_COUNT == 5) && ($bits(tag_t) == 5);
        logic fast_single_ready;

        if (FAST_SINGLE_STAGED) begin : fast_single_head_ready
            logic [1:0] src_ready;

            always_comb begin
                for (int s = 0; s < 2; s++) begin
                    logic [BUS_COUNT-1:0] eq_hi;
                    logic [BUS_COUNT-1:0] eq_lo;
                    logic hit_012;
                    logic hit_34_or_nw;

                    for (int b = 0; b < BUS_COUNT; b++) begin
                        eq_hi[b] = entry_unit_oh[0][s][b] && buses[b].valid &&
                            (buses[b].tag[4:3] == entry_tag[0][s][4:3]);
                        eq_lo[b] = buses[b].tag[2:0] == entry_tag[0][s][2:0];
                    end
                    hit_012 = (eq_hi[0] && eq_lo[0]) || (eq_hi[1] && eq_lo[1]) || (eq_hi[2] && eq_lo[2]);
                    hit_34_or_nw = !head_waiting[s] || (eq_hi[3] && eq_lo[3]) || (eq_hi[4] && eq_lo[4]);
                    src_ready[s] = hit_012 || hit_34_or_nw;
                end
                fast_single_ready = head_valid && src_ready[0] && src_ready[1];
            end
        end
        else begin : no_fast_single_head_ready
            assign fast_single_ready = 1'b0;
        end

        // An overtaken head is never ready in the same cycle.
        assign head_ready = overtakes || ((BYPASS && SPLIT_BYPASS) ?
            (bypass_cache_valid ? head_ready_cache : head_ready_nocache) :
            (FAST_SINGLE_STAGED ? fast_single_ready : (head_valid && (head_waiting & ~arrives) == '0)));
        assign head_non_cache_values = (BYPASS && SPLIT_BYPASS && !ADD_OFFSET) ?
            (overtakes ? entry_value[overtaker] : non_cache_values) : head_values;
        assign head_use_cache_bypass = (BYPASS && SPLIT_BYPASS && !ADD_OFFSET && !overtakes) ? use_cache_bypass : '0;
        if (ADD_OFFSET) begin : head_sum
            assign head_values[0] = non_bypass_values[0] + entry_offset[head];
            assign head_values[1] = raw_values[1];
        end
        else begin : head_plain
            assign head_values = overtakes ? entry_value[overtaker] : raw_values;
        end
    end
    else if (BYPASS) begin : bypassed
        logic [1:0] arrives; // a waiting head operand is on bypass
        tag_t [1:0] wanted;

        assign wanted = entry_tag[head];

        always_comb begin
            for (int source = 0; source < 2; source++) begin
                arrives[source] = head_waiting[source] && bypass.valid && bypass.tag == wanted[source];
                head_values[source] = head_waiting[source] ? bypass.value : held[source];
            end
        end

        assign head_ready = head_valid && (head_waiting & ~arrives) == '0;
        assign head_non_cache_values = head_values;
        assign head_use_cache_bypass = '0;
    end
    else begin : registered
        assign head_ready = head_valid && head_waiting == '0;
        assign head_values = held;
        assign head_non_cache_values = held;
        assign head_use_cache_bypass = '0;
    end

`ifndef SYNTHESIS
    always @(posedge clk or negedge n_rst) begin
        if (n_rst && !flush && push && !head_leaves && count == COUNT_W'(DEPTH)) begin
            $fatal(1, "operand_queue: push into a full queue of %0d entries", DEPTH);
        end
        if (n_rst && pop && !head_ready) begin
            $fatal(1, "operand_queue: pop without a ready head");
        end
    end
`endif
endmodule
`endif // OPERAND_QUEUE_SV
