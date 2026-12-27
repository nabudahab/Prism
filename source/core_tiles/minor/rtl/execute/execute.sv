`ifndef EXECUTE_SV
`define EXECUTE_SV
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"
`include "register_file_if.vh"
`include "register_file.sv"
`include "fu_pipeline.sv"
`include "operand_queue.sv"
`include "scoreboard.sv"
`include "int_unit.sv"
`include "mul_unit.sv"
`include "div_unit.sv"

// Minor's execute stage: gem5 MinorCPU Execute (src/cpu/minor/execute.cc)
// with its input buffer, in-order issue to a pool of functional units,
// scoreboard, in-flight queue and in-order commit, and the architectural
// integer registers.
//
// Each cycle follows gem5's evaluate order: take group_in into the input
// buffer, take a pending interrupt (no commit or issue that cycle), run the
// commit loop over the in-flight head, then issue from the input buffer, then
// advance every unit's token pipeline. Everything commit does is visible to
// issue in the same cycle: register clears, units it unstalls, the stream
// change that makes issue discard the whole input buffer.
//
// Timing follows gem5; data follows the hardware rules of the Minor contract:
// functional units compute on the scoreboard's schedule and park results in
// their result RAMs (entry_done marks them), and commit reads only those and
// registers. An operand comes from the register file, a result RAM or a
// result bus at issue, or waits in its unit's operand queue for its writer's
// result on the bus of the writer's unit; with LOAD_USE_BYPASS the oldest
// waiting op of an INT, MUL or DIV unit also takes load data from
// memory_result in the cycle it appears. An access's operand queue adds its
// offset to the base when it takes the base, so memory_request's address
// comes from flip-flops. A system micro-op's rs1 operand is the newest older
// write that commits in the same cycle (a load value included), else the
// register file.
// A stream change makes every in-flight micro-op wrong-path: it ends the
// current stream's hold on the scoreboard's writers and flushes the units'
// operand queues, while the gem5 scoreboard and the unit token pipelines keep
// each wrong-path micro-op until commit discards it at its unit's front.
//
// In-flight micro-ops hold consecutive tags modulo 2**TAG_W, at most
// INFLIGHT_DEPTH at a time, which leaves at least SPARE_TAGS tags free behind
// tail: a tag that issues in a cycle belongs to no micro-op in flight at the
// cycle's start, not even to one that leaves in it. Wrong-path ones are always
// the oldest, so wrong_count gives each entry's stream. What commit reads of a
// micro-op lives in LUT RAMs without reset, split in two banks by tag
// parity. Each cycle issue writes the next free row of both; commit reads the
// control word of every lane of its window and the whole entry of at most one
// micro-op per bank, the one that can make a record.
// head, tail, the counts and the per-entry flags are flip-flops, and a slot is
// read only between issue and commit. The input buffer likewise keeps whole
// micro-ops in RAM and one current-stream bit per slot in flip-flops.
//
// Commit window: LANES = COMMIT_LANES in-flight entries from the head are
// examined per cycle; lane k is the k-th entry. At most COMMIT_LIMIT records
// (retirements and trap entries) are produced per cycle, and at most LANES
// micro-ops leave, so the micro-op behind n others leaves at least n / LANES
// cycles (rounded down) after the oldest. gem5's loop removes wrong-path
// micro-ops without a bound: when it removes more than LANES micro-ops in one
// cycle, the ones past the window leave later here.
// A wrong-path access that has entered the memory unit leaves as soon as the
// loop reaches it and memory_squashed counts it, without memory_response.
// The loop is evaluated three times with growing inputs so that no output
// depends on the input it feeds: early_chain (memory_response only) decides
// the early memory issue and memory_request; request_decision (adds
// memory_immediate) decides system_request and retired_before; decision
// (adds system_response) is everything else.
//
// The commit decision arrives late in the cycle, so what depends on it is
// computed early and selected: each lane's state (lane_t) and each record
// come from registers and the memory and system answers, every lane's loop
// step is evaluated in parallel, and memory_immediate enters through a select
// between the decisions evaluated for its three outcomes. Issue is planned for
// every number n of entries that can leave, decision.issues selects the plan,
// and where the plan ends selects the input buffer's next head. The
// candidates' places in the input buffer and whether a system micro-op may
// complete its CSR access are registered, so both sides start from flip-flops.
//
// Memory and system ports follow pipeline_pkg.vh and the lsq/system_unit
// contracts: memory_request never depends on memory_immediate, stream,
// head_valid and head_tag come from registers, system_request is held while
// the head system micro-op waits for done, and trap and commits belong to the
// cycle in which the instruction commits. branch is registered: the front end
// sees a commit's redirect in the next cycle.
// clk rising edge; n_rst asynchronous, active low.
module execute
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;
#(
    parameter bit SPLIT_LOAD_BYPASS = 1'b0
) (
    input logic clk,
    input logic n_rst,
    input uop_group_t group_in, // decode's registered group
    output logic can_reserve, // gem5 inputBuffer.canReserve() after this cycle's pops
    output branch_t branch, // registered at the end of the commit cycle, else BRANCH_NONE
    output stream_t stream, // current stream number
    output memory_fire_t memory_request,
    output logic memory_request_first, // the request precedes this cycle's response pop in commit order
    output logic [$clog2(LSQ_TRANSFERS+1)-1:0] memory_request_drop, // squashed accesses that leave before the request
    input logic memory_request_ready,
    input memory_response_t memory_response,
    input memory_response_t memory_immediate,
    input logic [$clog2(LSQ_TRANSFERS+1)-1:0] memory_squashed, // finished wrong-stream accesses ahead of memory_response
    output logic [$clog2(LSQ_TRANSFERS+1)-1:0] memory_drop, // the oldest of them, which leave this cycle
    output logic memory_commit,
    output logic memory_discard,
    output logic memory_response_commit, // commit evaluated with memory_immediate.valid = 0
    output logic memory_response_discard, // discard evaluated with memory_immediate.valid = 0
    input result_t memory_result,
    input logic memory_bypass_cache_valid,
    input logic memory_bypass_cache_live,
    input tag_t memory_bypass_cache_tag,
    input word_t memory_bypass_cache_value,
    input word_t memory_bypass_owed_value,
    input logic memory_bypass_owed_valid,
    input tag_t memory_bypass_owed_tag,
    output logic head_valid,
    output tag_t head_tag,
    input logic memory_idle, // gem5 !lsq.accessesInFlight()
    output system_request_t system_request,
    output logic [$clog2(COMMIT_LIMIT+1)-1:0] retired_before, // retirements this cycle older than system_request
    input system_response_t system_response,
    output trap_request_t trap,
    input word_t trap_target,
    input logic interrupt_pending,
    input logic [7:0] interrupt_cause,
    input logic wake_pending,
    output logic [$clog2(COMMIT_LIMIT+1)-1:0] retire_count, // retirements this cycle, trap entries excluded
    output commit_record_t [COMMIT_LIMIT-1:0] commits // record 0 oldest; other fields meaningful only with valid
);
    localparam int WIDTH = EXECUTE_INPUT_WIDTH;
    localparam int BUFFER = EXECUTE_INPUT_BUFFER;
    localparam int LANES = COMMIT_LANES; // the most micro-ops that leave the in-flight queue in a cycle
    localparam int DEPTH = INFLIGHT_DEPTH;
    localparam int COUNT_W = $clog2(DEPTH + 1);
    localparam int RETIRE_W = $clog2(COMMIT_LIMIT + 1);
    localparam int ISSUE_COUNT_W = $clog2(ISSUE_LIMIT + 1);
    // At least one input-buffer row is free, so equal pointers mean empty.
    localparam int BUFFER_INDEX_W = $clog2(BUFFER + 1);
    localparam int BUFFER_ROWS = 1 << BUFFER_INDEX_W;
    // In-flight tags and the two banks of the per-entry RAMs: tag bit 0
    // selects the bank and the other bits the row.
    localparam int TAGS = 1 << TAG_W;
    localparam int BANKS = 2;
    localparam int BANK_ROWS = TAGS / BANKS;
    // Register-file read ports: two per issue bank and one for the system
    // micro-op's operand.
    localparam int READ_PORTS = 2 * BANKS + 1;
    localparam int SYSTEM_READ_PORT = 2 * BANKS;

    if (EXECUTE_INPUT_WIDTH < 1 || EXECUTE_INPUT_WIDTH > 2 || ISSUE_LIMIT < 1 || ISSUE_LIMIT > 2 ||
            COMMIT_LIMIT < 1 || COMMIT_LIMIT > 2 || MEM_ISSUE_LIMIT < 1 || MEM_ISSUE_LIMIT > 2) begin : illegal_width
        $fatal(1, "EXECUTE_INPUT_WIDTH (%0d), ISSUE_LIMIT (%0d), MEM_ISSUE_LIMIT (%0d) and COMMIT_LIMIT (%0d) must be 1 or 2",
            EXECUTE_INPUT_WIDTH, ISSUE_LIMIT, MEM_ISSUE_LIMIT, COMMIT_LIMIT);
    end

    // COMMIT_LIMIT records need as many lanes. Lane numbers are compared with
    // the in-flight count, so a lane beyond the queue's capacity has no number.
    if (COMMIT_LANES < COMMIT_LIMIT || COMMIT_LANES > INFLIGHT_DEPTH) begin : illegal_commit_window
        $fatal(1, "COMMIT_LANES (%0d) must be from COMMIT_LIMIT (%0d) to INFLIGHT_DEPTH (%0d)", COMMIT_LANES,
            COMMIT_LIMIT, INFLIGHT_DEPTH);
    end

    // The memory unit presents one response per cycle.
    if (MEM_COMMIT_LIMIT != 1) begin : illegal_memory_commit_limit
        $fatal(1, "MEM_COMMIT_LIMIT (%0d) must be 1", MEM_COMMIT_LIMIT);
    end

    // A taken target with bit 1 set retires as a jump; only RV32C allows it.
    if (!C_EXTENSION) begin : illegal_isa
        $fatal(1, "the ISA must include C");
    end

    // The in-flight capacity, the tag width and the scoreboard's countdown
    // width are sums of these.
    if (!in_range(EXECUTE_INPUT_BUFFER, 1, SIZE_MOST)) begin : illegal_input_buffer
        $fatal(1, "EXECUTE_INPUT_BUFFER (%0d) must be from 1 to %0d", EXECUTE_INPUT_BUFFER, SIZE_MOST);
    end

    if (!(in_range(INT_UNITS, 1, COUNT_MOST) && in_range(LSQ_REQUESTS, 1, COUNT_MOST) &&
            in_range(LSQ_TRANSFERS, 1, COUNT_MOST))) begin : illegal_count
        $fatal(1, "INT_UNITS (%0d), LSQ_REQUESTS (%0d) and LSQ_TRANSFERS (%0d) must be from 1 to %0d", INT_UNITS,
            LSQ_REQUESTS, LSQ_TRANSFERS, COUNT_MOST);
    end

    // The decoder sends every multiply to a multiplier.
    if (!in_range(MUL_UNITS, M_EXTENSION ? 1 : 0, COUNT_MOST)) begin : illegal_multiplier_count
        $fatal(1, "MUL_UNITS (%0d) must be from 0 to %0d, and at least 1 when the ISA includes M", MUL_UNITS, COUNT_MOST);
    end

    if (!(in_range(INT_OP_LAT, 1, SIZE_MOST) && in_range(MUL_OP_LAT, 1, SIZE_MOST) && in_range(DIV_OP_LAT, 1, SIZE_MOST) &&
            in_range(DIV_ISSUE_LAT, 1, SIZE_MOST) && in_range(MEM_OP_LAT, 1, SIZE_MOST) &&
            in_range(MISC_OP_LAT, 1, SIZE_MOST))) begin : illegal_unit_latency
        $fatal(1, "INT_OP_LAT (%0d), MUL_OP_LAT (%0d), DIV_OP_LAT (%0d), DIV_ISSUE_LAT (%0d), MEM_OP_LAT (%0d) and MISC_OP_LAT (%0d) must be from 1 to %0d",
            INT_OP_LAT, MUL_OP_LAT, DIV_OP_LAT, DIV_ISSUE_LAT, MEM_OP_LAT, MISC_OP_LAT, SIZE_MOST);
    end

    if (!(in_range(INT_SRC_LAT, 0, SIZE_MOST) && in_range(MUL_SRC_LAT, 0, SIZE_MOST) &&
            in_range(DIV_SRC_LAT, 0, SIZE_MOST) && in_range(MEM_SRC_LAT, 0, SIZE_MOST) &&
            in_range(MEM_EXTRA_ASSUMED_LAT, 0, SIZE_MOST))) begin : illegal_source_latency
        $fatal(1, "INT_SRC_LAT (%0d), MUL_SRC_LAT (%0d), DIV_SRC_LAT (%0d), MEM_SRC_LAT (%0d) and MEM_EXTRA_ASSUMED_LAT (%0d) must be from 0 to %0d",
            INT_SRC_LAT, MUL_SRC_LAT, DIV_SRC_LAT, MEM_SRC_LAT, MEM_EXTRA_ASSUMED_LAT, SIZE_MOST);
    end

    // mul_unit and div_unit check these relations where they are built.
    // Without M neither is, and the same values stay illegal.
    if (!M_EXTENSION) begin : unbuilt_units
        if (MUL_STAGES < 1) begin : illegal_mul_latency
            $fatal(1, "MUL_OP_LAT (%0d) must be at least max(MUL_SRC_LAT (%0d), 1) + 1", MUL_OP_LAT, MUL_SRC_LAT);
        end

        if (!in_range(DIV_BITS, 1, 32)) begin : illegal_div_bits
            $fatal(1, "DIV_BITS (%0d) must be from 1 to 32", DIV_BITS);
        end

        if (DIV_CYCLES > DIV_STAGES) begin : illegal_div_cycles
            $fatal(1, "divider cycles (%0d) must not exceed DIV_OP_LAT - max(DIV_SRC_LAT, 1) (%0d): raise DIV_BITS or DIV_OP_LAT",
                DIV_CYCLES, DIV_STAGES);
        end

        if (DIV_ISSUE_LAT < DIV_OP_LAT) begin : illegal_div_issue_latency
            $fatal(1, "DIV_ISSUE_LAT (%0d) must be at least DIV_OP_LAT (%0d)", DIV_ISSUE_LAT, DIV_OP_LAT);
        end
    end

    if (LOAD_USE_BYPASS != 0 && LOAD_USE_BYPASS != 1) begin : illegal_load_bypass
        $fatal(1, "LOAD_USE_BYPASS (%0d) must be 0 or 1", LOAD_USE_BYPASS);
    end

    // Issue compares ages by tag offset and writes both banks' next rows every
    // cycle; both need free tags behind a full in-flight queue.
    if (TAGS < DEPTH + larger(ISSUE_LIMIT, BANKS)) begin : illegal_tag_width
        $fatal(1, "TAG_W (%0d) leaves fewer than %0d free tags with %0d micro-ops in flight", TAG_W,
            larger(ISSUE_LIMIT, BANKS), DEPTH);
    end

    if ((MEM_SRC_LAT > 1 ? MEM_SRC_LAT : 1) > MEM_OP_LAT) begin : illegal_memory_latency
        $fatal(1, "MEM_OP_LAT (%0d) must be at least max(MEM_SRC_LAT, 1)", MEM_OP_LAT);
    end

    typedef logic [TAG_W-2:0] bank_row_t;
    typedef logic [BUFFER_INDEX_W-1:0] buffer_row_t;

    // Row of the first tag at or after tag in bank.
    function automatic bank_row_t first_row(input tag_t tag, input int bank);
        return tag[TAG_W-1:1] + bank_row_t'(tag[0] && bank == 0);
    endfunction

    // Entries between the in-flight head and tag.
    function automatic tag_t tag_offset(input tag_t tag, input tag_t origin);
        return tag - origin;
    endfunction

    function automatic logic memory_kind(input uop_kind_t kind);
        return kind == KIND_LOAD || kind == KIND_STORE;
    endfunction

    // Executed by the system unit at the in-flight head.
    function automatic logic system_kind(input uop_kind_t kind);
        return kind == KIND_CSR || kind == KIND_ECALL || kind == KIND_EBREAK || kind == KIND_MRET ||
            kind == KIND_WFI || kind == KIND_FENCE || kind == KIND_FENCE_I;
    endfunction

    // Kinds whose entry waits for a result bus; the others are complete at
    // issue. A CSR result never reaches a bus: every CSR micro-op serializes,
    // so its consumers are wrong-path and wait until the stream change flushes
    // them.
    function automatic logic computed_kind(input uop_kind_t kind);
        return kind == KIND_ALU || kind == KIND_BRANCH || kind == KIND_JAL || kind == KIND_JALR ||
            kind == KIND_MUL || kind == KIND_DIV || kind == KIND_LOAD || kind == KIND_CSR;
    endfunction

    // Kinds an integer unit computes, with a branch outcome for each.
    function automatic logic integer_kind(input uop_kind_t kind);
        return kind == KIND_ALU || kind == KIND_BRANCH || kind == KIND_JAL || kind == KIND_JALR;
    endfunction

    // What the commit loop needs of an in-flight micro-op, read for every lane.
    typedef struct packed {
        logic no_cost;
        logic memory; // a load or store
        logic fault; // KIND_FAULT
        logic system; // executed by the system unit
        logic wfi;
        logic resolves; // an integer unit computes its branch outcome
        logic predicted_taken;
        logic serialize_after;

        prediction_t prediction;
    } control_t;

    // Compact record-side decision bits stored in flip-flops alongside
    // control_ff so system_response, the commit loop and reg_we avoid RAMD32
    // read delay on records[bank].entries.
    typedef struct packed {
        uop_kind_t kind;
        logic system;
        logic serialize_after;
        logic predicted_taken;
        logic pred_hits_trap; // predicted_target == trap_target (mtvec serializes on write)
        logic csr_legal;
        csridx_t csr_address;
        logic write_rd;
        logic rd_nz;
    } record_meta_t;

    // What commit needs of the micro-ops it records.
    typedef struct packed {
        word_t pc;
        word_t instruction;
        logic compressed;

        prediction_t prediction;
        logic tried_predict;
        logic predicted_taken;
        word_t predicted_target;

        predictor_id_t predictor_id;
        uop_kind_t kind;
        logic system; // executed by the system unit
        logic any_unit;
        logic write_rd; // marked a scoreboard destination at issue

        regidx_t rd;
        logic read_rs1;

        regidx_t rs1;
        word_t imm;
        logic is_call;
        logic is_return;
        logic serialize_after;
        logic [7:0] fault_cause;

        csr_op_t csr_op;
        logic csr_immediate;
        logic csr_read;
        logic csr_write;
        logic csr_legal;

        csridx_t csr_address;
    } entry_t;

    logic halted; // a terminal WFI committed; execute is idle until reset
    logic sleeping; // a WFI suspended fetch; the wake branch or an interrupt ends it
    logic pc_known; // arch_pc holds a committed PC
    word_t arch_pc; // PC after the last record: mepc of an interrupt, the wake target
    prediction_t last_prediction; // prediction number of the last popped micro-op
    logic flush_pending; // discard the input buffer: the cycle after an interrupt or wake

    (* max_fanout = 24 *) tag_t head;
    (* max_fanout = 24 *) tag_t tail; // the next micro-op's tag: head + count
    logic [COUNT_W-1:0] count;
    logic [COUNT_W-1:0] wrong_count; // the oldest wrong_count entries predate the current stream
    (* max_fanout = 24 *) tag_t current_tag; // the oldest current-stream entry: head + wrong_count
    logic [TAGS-1:0] entry_in_lsq; // the access entered the memory unit
    logic [TAGS-1:0] entry_done; // complete: its result is in its unit's result RAM, or it has none

    // gem5 lastMemBarrier: the youngest FENCE in flight.
    logic barrier_valid;
    tag_t barrier_tag;

    // A current-stream micro-op that issue has not passed, in program order:
    // in the input buffer, or in group_in, which the row it will take stands
    // for.
    typedef struct packed {
        logic valid;
        buffer_row_t row;
        logic lane;
    } slot_t;

    // Input buffer: groups in arrival order, RAM rows stored_head up to
    // stored_tail.
    buffer_row_t stored_head;
    buffer_row_t stored_tail;
    logic [BUFFER_ROWS-1:0][WIDTH-1:0] stored_current; // the slot arrived with a current-stream micro-op
    // The oldest ISSUE_LIMIT micro-ops of the buffer that issue has not
    // passed. The next free tag's parity names the bank of the first.
    slot_t [BANKS-1:0] stored_slot;

    assign head_valid = count != '0;
    assign head_tag = head;

    logic [FU_COUNT-1:0] unit_push;
    tag_t [FU_COUNT-1:0] unit_push_tag;
    logic [FU_COUNT-1:0] unit_complete;
    logic [FU_COUNT-1:0] unit_stalled;
    tag_t [FU_COUNT-1:0] unit_front;
    tag_t [FU_COUNT-1:0] unit_next_front;
    logic [FU_COUNT-1:0] unit_insert_ready;

    for (genvar unit_index = 0; unit_index < FU_COUNT; unit_index++) begin : pipelines
        fu_pipeline #(
            .OP_LAT(fu_op_lat(fu_class_of(unit_index))),
            .ISSUE_LAT(fu_issue_lat(fu_class_of(unit_index)))
        ) timing (
            .clk(clk),
            .n_rst(n_rst),
            .push(unit_push[unit_index]),
            .push_tag(unit_push_tag[unit_index]),
            .complete(unit_complete[unit_index]),
            .stalled(unit_stalled[unit_index]),
            .front_tag(unit_front[unit_index]),
            .next_front_tag(unit_next_front[unit_index]),
            .insert_ready(unit_insert_ready[unit_index])
        );
    end

    logic flush_units;
    logic [FU_COUNT-1:0] datapath_push;
    operand_t [FU_COUNT-1:0][1:0] datapath_operands;
    int_operation_t [FU_COUNT-1:0] int_payload;
    mul_operation_t [FU_COUNT-1:0] mul_payload;
    div_operation_t [FU_COUNT-1:0] div_payload;
    memory_operation_t memory_payload;
    result_t unit_result [FU_COUNT];
    branch_outcome_t unit_outcome [FU_COUNT];
    logic [INT_UNITS-1:0] unit_outcome_has_branch;
    logic [INT_UNITS-1:0] unit_outcome_changes;
    result_t commit_bus;
    result_t [BUS_COUNT-1:0] buses;
    result_t [BUS_COUNT-1:0] bus_r; // registered result buses read by operand queues in the next cycle

    // A load's value is on memory_result no later than its commit, except that
    // a load the memory unit completes as it is placed has it on commit_bus
    // only. The memory unit drives no other load's result in that cycle (lsq
    // contract, checked below), so one bus carries both.
    always_comb begin
        for (int index = 0; index < FU_MEM_INDEX; index++) begin
            buses[index] = unit_result[index];
        end
        buses[FU_MEM_INDEX] = memory_result.valid ? memory_result : commit_bus;
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            bus_r <= '0;
        end
        else if (flush_units) begin
            for (int index = 0; index < BUS_COUNT; index++) begin
                bus_r[index].valid <= 1'b0;
            end
        end
        else begin
            bus_r <= buses;
        end
    end

    for (genvar unit_index = 0; unit_index < FU_COUNT; unit_index++) begin : units
        if (unit_index < FU_FIRST_MUL) begin : integer_unit
            int_unit #(
                .STAGED_BUSES(1'b1),
                .SPLIT_BYPASS(SPLIT_LOAD_BYPASS)
            ) datapath (
                .clk(clk),
                .n_rst(n_rst),
                .flush(flush_units),
                .push(datapath_push[unit_index]),
                .push_operation(int_payload[unit_index]),
                .push_operands(datapath_operands[unit_index]),
                .buses(bus_r),
                .load_result(memory_result),
                .bypass_cache_valid(memory_bypass_cache_valid),
                .bypass_cache_live(memory_bypass_cache_live),
                .bypass_cache_tag(memory_bypass_cache_tag),
                .bypass_cache_value(memory_bypass_cache_value),
                .bypass_owed_value(memory_bypass_owed_value),
                .bypass_owed_valid(memory_bypass_owed_valid),
                .bypass_owed_tag(memory_bypass_owed_tag),
                .result(unit_result[unit_index]),
                .outcome(unit_outcome[unit_index]),
                .outcome_has_branch(unit_outcome_has_branch[unit_index]),
                .outcome_changes(unit_outcome_changes[unit_index])
            );
        end
        else if (unit_index < FU_FIRST_DIV) begin : multiply_unit
            mul_unit #(
                .STAGED_BUSES(1'b1)
            ) datapath (
                .clk(clk),
                .n_rst(n_rst),
                .flush(flush_units),
                .push(datapath_push[unit_index]),
                .push_operation(mul_payload[unit_index]),
                .push_operands(datapath_operands[unit_index]),
                .buses(bus_r),
                .load_result(memory_result),
                .result(unit_result[unit_index])
            );
            assign unit_outcome[unit_index] = '0;
        end
        else if (unit_index < FU_MEM_INDEX) begin : divide_unit
            div_unit #(
                .STAGED_BUSES(1'b1)
            ) datapath (
                .clk(clk),
                .n_rst(n_rst),
                .flush(flush_units),
                .push(datapath_push[unit_index]),
                .push_operation(div_payload[unit_index]),
                .push_operands(datapath_operands[unit_index]),
                .buses(bus_r),
                .load_result(memory_result),
                .result(unit_result[unit_index])
            );
            assign unit_outcome[unit_index] = '0;
        end
        else if (unit_index == FU_MEM_INDEX) begin : memory_unit
            assign unit_result[unit_index] = memory_result;
            assign unit_outcome[unit_index] = '0;
        end
        else begin : miscellaneous_unit
            assign unit_result[unit_index] = '0;
            assign unit_outcome[unit_index] = '0;
        end
    end

    // Loads and stores between issue and their transfer to the memory unit,
    // in issue order; the head is the access the memory unit's front holds.
    logic memory_head_valid;
    logic memory_head_ready;
    memory_operation_t memory_head;
    word_t [1:0] memory_operands; // address (rs1 plus offset), store data (rs2)
    word_t memory_offset; // of the access memory_payload describes
    (* max_fanout = 24 *) logic early_issue;

    operand_queue #(
        .DEPTH(MEM_OP_LAT),
        .payload_t(memory_operation_t),
        .ADD_OFFSET(1'b1),
        .STAGED_BUSES(1'b1)
    ) memory_waiting (
        .clk(clk),
        .n_rst(n_rst),
        .flush(flush_units),
        .push(datapath_push[FU_MEM_INDEX]),
        .push_payload(memory_payload),
        .push_operands(datapath_operands[FU_MEM_INDEX]),
        .push_offset(memory_offset),
        .buses(bus_r),
        .bypass('0),
        .bypass_cache_valid(1'b0),
        .bypass_cache_live(1'b0),
        .bypass_cache_tag('0),
        .bypass_cache_value('0),
        .bypass_owed_value('0),
        .bypass_owed_valid(1'b0),
        .bypass_owed_tag('0),
        .pop(early_issue),
        .head_valid(memory_head_valid),
        .head_ready(memory_head_ready),
        .head_payload(memory_head),
        .head_values(memory_operands),
        .head_non_cache_values(),
        .head_use_cache_bypass()
    );

    register_file_if #(
        .REGISTER_COUNT(REGISTER_COUNT),
        .DATA_WIDTH(WORD_W),
        .READ_PORTS(READ_PORTS),
        .WRITE_PORTS(COMMIT_LIMIT),
        .ADDRESS_WIDTH(REG_W)
    ) registers_if ();

    register_file #(
        .REGISTER_COUNT(REGISTER_COUNT),
        .DATA_WIDTH(WORD_W),
        .READ_PORTS(READ_PORTS),
        .WRITE_PORTS(COMMIT_LIMIT),
        .ADDRESS_WIDTH(REG_W),
        .CONSTANT_MASK(REGISTER_COUNT'(1)), // x0 is wired to zero.
        .BANKED_RAM(1'b1),
        .RESET_MODE("async")
    ) registers (
        .clk(clk),
        .n_rst(n_rst),
        .rfif(registers_if)
    );

    // Per-entry RAMs. Issue writes the candidate with tag parity bank into that
    // bank's next free row, whether or not it issues; commit reads every lane's
    // control word and, in each bank, the oldest current-stream entry.
    localparam int LANE_READS = (LANES + BANKS - 1) / BANKS; // window lanes a bank can hold
    localparam int COPY_READS = 4; // the most readers of one lut_ram
    localparam int CONTROL_COPIES = (LANE_READS + COPY_READS - 1) / COPY_READS;

    bank_row_t [BANKS-1:0] issue_row;
    entry_t [BANKS-1:0] issue_entry;
    control_t [BANKS-1:0] issue_control;
    record_meta_t [BANKS-1:0] issue_record_meta;
    fu_index_t [BANKS-1:0] issue_unit;
    entry_t [BANKS-1:0] record_entry;
    record_meta_t [BANKS-1:0] record_meta_r; // registered meta_ff[bank][record_row_r[bank]]
    record_meta_t [BANKS-1:0] record_meta;
    tag_t [BANKS-1:0] record_tag;
    control_t [BANKS-1:0][BANK_ROWS-1:0] control_ff;
    record_meta_t [BANKS-1:0][BANK_ROWS-1:0] meta_ff;
    control_t [LANES-1:0] lane_control_r; // registered control_ff for commit window lanes 0..LANES-1
    logic [LANES-1:0] lane_in_lsq_r; // registered entry_in_lsq[head + k] for lanes 0..LANES-1
    logic [LANES-1:0] lane_done_r; // registered entry_done[head + k] for lanes 0..LANES-1
    (* max_fanout = 16 *) tag_t [BANKS-1:0][1:0] operand_writer; // writer of each issue bank's rs1 and rs2
    fu_index_t [REGISTER_COUNT-1:0] reg_writer_unit; // unit entered by each register's youngest writer
    (* max_fanout = 24 *) bank_row_t [BANKS-1:0] record_row_r; // registered first_row(current_tag, bank)
    (* max_fanout = 24 *) bank_row_t [BANKS-1:0] lane_row_r; // registered first_row(head, bank)

    assign record_meta = record_meta_r;

    for (genvar bank = 0; bank < BANKS; bank++) begin : records
        bank_row_t record_row;

        assign record_row = record_row_r[bank];
        assign record_tag[bank] = {record_row, 1'(bank)};

        lut_ram #(
            .WIDTH($bits(entry_t)),
            .ADDRESS_WIDTH(TAG_W - 1)
        ) entries (
            .clk(clk),
            .write_enable(1'b1),
            .write_address(issue_row[bank]),
            .write_data(issue_entry[bank]),
            .read_address(record_row),
            .read_data(record_entry[bank])
        );

        always_ff @(posedge clk) begin
            control_ff[bank][issue_row[bank]] <= issue_control[bank];
            meta_ff[bank][issue_row[bank]] <= issue_record_meta[bank];
        end
    end

    // Result RAMs, one per unit and indexed by tag: a unit delivers at most one
    // result per cycle. Commit reads the result of the micro-op at the unit's
    // front (loads commit through the memory unit's answer instead), issue the
    // results its operands name. Each issue bank reads its own copy, so that a
    // copy has no more than the three read ports of a distributed RAM
    // primitive; Placebo builds a RAM with more than four from flip-flops.
    word_t [FU_COUNT-1:0] front_value;
    branch_outcome_t [INT_UNITS-1:0] front_outcome;
    logic [INT_UNITS-1:0] front_has_branch_r; // registered front_outcome[u].reason != BRANCH_NONE
    logic [INT_UNITS-1:0] front_changes_r; // registered branch_changes_stream(front_outcome[u].reason)
    word_t [BANKS-1:0][1:0][FU_COUNT-1:0] result_read; // [issue bank][source][unit]

    for (genvar unit_index = 0; unit_index < FU_COUNT; unit_index++) begin : results
        if (unit_index == FU_FIRST_DIV && M_EXTENSION && DIV_ISSUE_LAT >= DIV_OP_LAT) begin : div_single
            // With DIV_ISSUE_LAT >= DIV_OP_LAT, fu_pipeline blocks a second
            // division until the first commits, so one 32-bit register holds
            // the sole live divider result (saving 120 LUTRAMs).
            word_t div_value_r;

            always_ff @(posedge clk) begin
                if (unit_result[unit_index].valid) begin
                    div_value_r <= unit_result[unit_index].value;
                end
            end

            assign front_value[unit_index] = div_value_r;
            for (genvar reader = 0; reader < BANKS; reader++) begin : copies
                for (genvar source = 0; source < 2; source++) begin : sources
                    assign result_read[reader][source][unit_index] = div_value_r;
                end
            end
        end
        else if (unit_index <= FU_MEM_INDEX) begin : computed
            for (genvar reader = 0; reader < BANKS; reader++) begin : copies
                localparam bit COMMIT_READS = reader == 0 && unit_index != FU_MEM_INDEX;
                localparam int VALUE_READS = COMMIT_READS ? 3 : 2; // rs1, rs2, then commit
                tag_t [VALUE_READS-1:0] value_tag;
                word_t [VALUE_READS-1:0] value_read;

                lut_ram #(
                    .WIDTH(WORD_W),
                    .ADDRESS_WIDTH(TAG_W),
                    .READ_PORTS(VALUE_READS)
                ) values (
                    .clk(clk),
                    .write_enable(unit_result[unit_index].valid),
                    .write_address(unit_result[unit_index].tag),
                    .write_data(unit_result[unit_index].value),
                    .read_address(value_tag),
                    .read_data(value_read)
                );

                for (genvar source = 0; source < 2; source++) begin : sources
                    assign value_tag[source] = operand_writer[reader][source];
                    assign result_read[reader][source][unit_index] = value_read[source];
                end
                if (COMMIT_READS) begin : commit_read
                    assign value_tag[2] = unit_front[unit_index];
                    assign front_value[unit_index] = value_read[2];
                end
            end

            if (unit_index == FU_MEM_INDEX) begin : no_commit_read
                assign front_value[unit_index] = '0;
            end
        end
        else begin : idle
            assign front_value[unit_index] = '0;
            for (genvar reader = 0; reader < BANKS; reader++) begin : operands
                assign result_read[reader][0][unit_index] = '0;
                assign result_read[reader][1][unit_index] = '0;
            end
        end

        if (unit_index < INT_UNITS) begin : resolved
            logic [TAGS-1:0] outcome_has_branch_ff;
            logic [TAGS-1:0] outcome_changes_ff;
            logic res_has_branch;
            logic res_changes;
            logic adv_front;
            logic stay_hb;
            logic adv_hb;
            logic stay_ch;
            logic adv_ch;

            lut_ram #(
                .WIDTH($bits(branch_outcome_t)),
                .ADDRESS_WIDTH(TAG_W)
            ) outcomes (
                .clk(clk),
                .write_enable(unit_result[unit_index].valid),
                .write_address(unit_result[unit_index].tag),
                .write_data(unit_outcome[unit_index]),
                .read_address(unit_front[unit_index]),
                .read_data(front_outcome[unit_index])
            );

            // Mirror the two commit-loop outcome flags in flip-flops and
            // register the unit-front bits to remove outcomes RAMD32 from the
            // commit loop start.
            assign res_has_branch = unit_outcome_has_branch[unit_index];
            assign res_changes = unit_outcome_changes[unit_index];
            assign adv_front = !unit_stalled[unit_index] || unit_complete[unit_index];
            assign stay_hb = (unit_result[unit_index].valid && unit_result[unit_index].tag == unit_front[unit_index]) ?
                res_has_branch : outcome_has_branch_ff[unit_front[unit_index]];
            assign adv_hb = (unit_result[unit_index].valid && unit_result[unit_index].tag == unit_next_front[unit_index]) ?
                res_has_branch : outcome_has_branch_ff[unit_next_front[unit_index]];
            assign stay_ch = (unit_result[unit_index].valid && unit_result[unit_index].tag == unit_front[unit_index]) ?
                res_changes : outcome_changes_ff[unit_front[unit_index]];
            assign adv_ch = (unit_result[unit_index].valid && unit_result[unit_index].tag == unit_next_front[unit_index]) ?
                res_changes : outcome_changes_ff[unit_next_front[unit_index]];

            always_ff @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    outcome_has_branch_ff <= '0;
                    outcome_changes_ff <= '0;
                    front_has_branch_r[unit_index] <= 1'b0;
                    front_changes_r[unit_index] <= 1'b0;
                end
                else begin
                    if (unit_result[unit_index].valid) begin
                        outcome_has_branch_ff[unit_result[unit_index].tag] <= res_has_branch;
                        outcome_changes_ff[unit_result[unit_index].tag] <= res_changes;
                    end
                    front_has_branch_r[unit_index] <= adv_front ? adv_hb : stay_hb;
                    front_changes_r[unit_index] <= adv_front ? adv_ch : stay_ch;
                end
            end
        end
    end

    // What the commit loop knows about lane k before it runs. The class bits
    // (in_memory, access, discard, fault, system, done) are exclusive and come
    // from registers; an occupied lane in none of them ends the loop. Every
    // lane before a lane the loop reaches has popped, so the loop state at a
    // lane (records so far, system and branch information seen) follows from
    // the older lanes' registers too. Only response and memory_front come from
    // the memory unit.
    typedef struct packed {
        logic occupied;
        logic wrong;
        logic in_memory; // entered the memory unit: leaves only with its response
        logic access; // a current-stream access that can leave: only through memory_immediate
        logic discard; // a wrong-path micro-op that can leave: popped without a record
        logic fault; // KIND_FAULT that can leave: enters a trap
        logic system; // a current-stream system micro-op that can leave once the system unit is done
        logic done; // any other current-stream micro-op that can leave, with its result in
        logic wfi;
        logic response; // memory_response is this entry's
        logic memory_front; // the access that can early-issue this cycle
        logic changes_stream; // committing without a trap changes stream
        logic last_record; // its record would be the COMMIT_LIMIT-th of the cycle
        logic system_before; // an older lane holds a current-stream system micro-op
        logic branch_before; // an older lane's record carries branch information
    } lane_t;

    tag_t [LANES-1:0] lane_tag;
    control_t [LANES-1:0] lane_control;
    lane_t [LANES-1:0] lane;
    logic [LANES-1:0] lane_squashed; // a finished wrong-path access that leaves without memory_response
    logic [LANES-1:0] oldest_current; // one-hot: lane wrong_count, if it is in the window
    tag_t [FU_COUNT-1:0] unit_front_dist_r; // registered unit_front[u] - head; keeps head off front_lane/complete_after
    tag_t [FU_COUNT-1:0] unit_front_dist;
    tag_t wait_offset_r; // registered memory_head.wait_tag - head for MEM_OP_LAT == 1
    logic [FU_COUNT-1:0][LANES-1:0] front_lane; // lane k is at the front of the unit's token pipeline
    tag_t memory_front_tag;
    logic early_possible_alone; // memory front ready without checking memory_request_ready
    logic early_possible; // the memory unit's front can early-issue, producers aside
    // Iterations in which the early memory issue is eligible; since reaches
    // is a prefix, OR-prefix of open matches the lowest set bit without a
    // ripple priority encoder.
    logic [LANES:0] open_alone;
    logic [LANES:0] open_r1;
    logic full_loop; // instructions commit, not only memory responses

    for (genvar unit_index = 0; unit_index < FU_COUNT; unit_index++) begin : front_dists
        assign unit_front_dist[unit_index] = unit_front_dist_r[unit_index];
    end

    for (genvar k = 0; k < LANES; k++) begin : commit_lanes
        assign lane_tag[k] = head + tag_t'(k);
        assign lane_control[k] = lane_control_r[k];
        assign oldest_current[k] = wrong_count == COUNT_W'(k);
        for (genvar unit_index = 0; unit_index < FU_COUNT; unit_index++) begin : fronts
            assign front_lane[unit_index][k] = unit_stalled[unit_index] && unit_front_dist[unit_index] == tag_t'(k);
        end
    end

    // The memory operand queue holds exactly the current-stream accesses that
    // have not entered the memory unit, so a ready queue head that is also the
    // unit's front may enter it.
    always_comb begin
        memory_front_tag = unit_front[FU_MEM_INDEX];
        early_possible_alone = unit_stalled[FU_MEM_INDEX] && memory_head_ready && memory_head.tag == memory_front_tag;
        early_possible = early_possible_alone && memory_request_ready;
    end

    // Holds a count of lanes or of memory-unit accesses.
    localparam int POP_W = $clog2((LANES > LSQ_TRANSFERS ? LANES : LSQ_TRANSFERS) + 1);
    logic [LANES-1:0] lane_resp_match; // tag match without memory_response.valid
    (* max_fanout = 24 *) logic resp_valid;

    assign resp_valid = memory_response.valid;

    always_comb begin
        logic [LANES-1:0] lane_cur_sys;
        logic [LANES-1:0] lane_cur_branch;

        for (int k = 0; k < LANES; k++) begin
            control_t control;
            logic [FU_COUNT-1:0] fronts;
            logic [POP_W-1:0] in_memory_before; // older lanes in the memory unit
            logic leaves; // no-cost or at its unit's front, and not in the memory unit
            logic has_branch; // committing without a trap sends branch information
            logic [INT_UNITS-1:0] branches; // the outcome of the integer unit it fronts
            logic [INT_UNITS-1:0] changes;

            control = lane_control[k];
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                fronts[unit] = front_lane[unit][k];
            end
            for (int unit = 0; unit < INT_UNITS; unit++) begin
                branches[unit] = front_lane[unit][k] && front_has_branch_r[unit];
                changes[unit] = front_lane[unit][k] && front_changes_r[unit];
            end
            has_branch = control.serialize_after || (control.resolves ? |branches : control.predicted_taken);
            lane[k].occupied = count > COUNT_W'(k);
            lane[k].wrong = wrong_count > COUNT_W'(k);
            lane[k].in_memory = lane_in_lsq_r[k];
            // Whether the micro-op leaves is the late part of each class.
            leaves = !lane[k].in_memory && (control.no_cost || (|fronts));
            lane[k].access = leaves && (!lane[k].wrong && control.memory);
            // Accesses enter the memory unit in order, so the lanes in it
            // name its oldest entries.
            in_memory_before = '0;
            for (int older = 0; older < k; older++) begin
                in_memory_before = in_memory_before + POP_W'(lane_in_lsq_r[older]);
            end
            lane_squashed[k] = lane[k].occupied && lane[k].in_memory && in_memory_before < POP_W'(memory_squashed);
            lane[k].discard = (leaves && lane[k].wrong) || lane_squashed[k];
            lane[k].fault = leaves && (!lane[k].wrong && control.fault);
            lane[k].system = leaves && (!lane[k].wrong && control.system);
            lane[k].done = leaves && ((!lane[k].wrong && lane_done_r[k]) &&
                !(control.memory || control.fault || control.system));
            lane[k].wfi = control.wfi;
            lane_resp_match[k] = lane[k].in_memory && memory_response.tag == lane_tag[k];
            lane[k].response = lane_resp_match[k] && resp_valid;
            lane[k].memory_front = front_lane[FU_MEM_INDEX][k];
            lane[k].changes_stream = control.serialize_after ||
                (control.resolves ? |changes : control.predicted_taken);
            lane[k].last_record = k >= COMMIT_LIMIT - 1 && |(oldest_current & (LANES'(1) << (k - (COMMIT_LIMIT - 1))));
            lane_cur_sys[k] = lane[k].occupied && !lane[k].wrong && control.system;
            lane_cur_branch[k] = lane[k].occupied && !lane[k].wrong && has_branch;
        end
        for (int k = 0; k < LANES; k++) begin
            lane[k].system_before = |(lane_cur_sys & ~({LANES{1'b1}} << k));
            lane[k].branch_before = |(lane_cur_branch & ~({LANES{1'b1}} << k));
        end
    end

    // The entry behind the window. It stays in this cycle, but when every lane
    // has left, gem5's loop takes its memory answer, and ends there if that
    // makes the COMMIT_LIMIT-th record or a trap. No access then enters the
    // memory unit behind it.
    logic next_ends_r1;

    always_comb begin
        tag_t next_tag;
        logic next_answered_r1;

        next_tag = head + tag_t'(LANES);
        next_answered_r1 = entry_in_lsq[next_tag] && memory_response.tag == next_tag;
        next_ends_r1 = next_answered_r1 && (wrong_count == COUNT_W'(LANES - (COMMIT_LIMIT - 1)) ||
            (memory_response.fault && wrong_count <= COUNT_W'(LANES)));
    end

    // gem5 issues the memory unit's front into the memory unit, at most once
    // per cycle, in the first loop iteration that finds its producers gone
    // (head.execSeqNum > m.instToWaitFor) and takes no memory response. An
    // early issue after a system micro-op of the same cycle is not taken:
    // every such micro-op ends the loop, makes younger accesses wrong-path, or
    // (FENCE) holds younger accesses through their barrier wait.
    //
    // gem5 retires a micro-op whose operand came late as soon as the operand is
    // there; here it waits for its unit. When the access behind it is in the
    // memory unit, gem5's head is by then that access, and commit does not run
    // until it has its response, so no early issue happens either.
    logic behind_waits_r; // the micro-op at head is late in this way, and the one behind it is in the memory unit

    always_comb begin
        tag_t wait_offset;
        logic writer_gone; // the awaited writer is not in flight ahead of the access
        logic behind_answered; // memory_response is for the access behind the head

        behind_answered = memory_response.tag == head + tag_t'(1);
        wait_offset = (MEM_OP_LAT == 1) ? wait_offset_r : tag_offset(memory_head.wait_tag, head);
        writer_gone = !memory_head.wait_valid || wait_offset >= unit_front_dist[FU_MEM_INDEX];
        for (int k = 0; k < LANES; k++) begin
            open_alone[k] = (lane[k].occupied && !lane[k].system_before) && !lane_squashed[k] && (writer_gone || wait_offset < tag_t'(k));
            open_r1[k] = open_alone[k] && !lane_resp_match[k] && !(behind_waits_r && !behind_answered);
            open_alone[k] = open_alone[k] && !behind_waits_r;
        end
        open_alone[LANES] = int'(count) > LANES && (writer_gone || int'(wait_offset) < LANES) &&
            !(lane[LANES-1].system_before || (!lane[LANES-1].wrong && lane_control[LANES-1].system));
        open_r1[LANES] = open_alone[LANES] && !next_ends_r1 && !(behind_waits_r && !behind_answered);
        open_alone[LANES] = open_alone[LANES] && !behind_waits_r;
    end

    typedef struct packed {
        logic [LANES-1:0] pop; // leaves the in-flight queue
        logic [LANES-1:0] commit; // produces a record: retirement or trap entry
        logic [LANES-1:0] trap;
        logic [LANES-1:0] by_response; // popped through memory_response
        logic [LANES-1:0] by_immediate; // popped through memory_immediate after its early issue
        logic [LANES-1:0] system; // system_request is this lane's
        logic [LANES:0] early; // the early memory issue happens before this lane
    } chain_t;

    typedef enum logic [1:0] {
        CHAIN_EARLY,   // stops at the early-issued access and at a system micro-op
        CHAIN_REQUEST, // completes the early-issued access, stops at a system micro-op after its request
        CHAIN_FULL
    } chain_mode_t;

    // gem5's commit loop over the window. Each lane is one loop iteration on
    // the in-flight head: a memory response first; else an early memory issue
    // (at most one per cycle), then a no-cost micro-op or the micro-op at its
    // unit's front. The loop ends at the first micro-op that cannot complete,
    // a trap, a stream change or COMMIT_LIMIT records. With instructions low
    // (gem5 can_commit_insts) only a memory response commits.
    //
    // Each lane's step is a few gates on its lane_t bits and the late inputs
    // (response_fault, the immediate, the system answer), all lanes in
    // parallel; the loop reaches lane k when every older lane steps past
    // (reaches[k], a prefix AND). memory_response and memory_immediate are
    // never valid together (lsq contract), so the one memory pop per cycle
    // needs no check of its own and an immediate answer hides the response.
    function automatic chain_t commit_chain(
        input chain_mode_t mode,
        input lane_t [LANES-1:0] lanes,
        input logic [LANES-1:0] resp_match,
        input logic response_valid,
        input logic enabled,
        input logic instructions,
        input logic [LANES:0] early_lane, // where the early issue happens; zero without instructions
        input logic response_fault,
        input logic immediate_valid,
        input logic immediate_fault,
        input logic answer_done,
        input logic answer_exception,
        input logic answer_stops // exception || redirect || suspend || halt
    );
        chain_t result;
        logic [LANES-1:0] by_response;
        logic [LANES-1:0] by_immediate;
        logic [LANES-1:0] requests;
        logic [LANES-1:0] pops;
        logic [LANES-1:0] traps; // pops with a trap
        logic [LANES-1:0] steps; // the loop goes on past lane k
        logic [LANES:0] reaches;

        result = '0;
        for (int k = 0; k < LANES; k++) begin
            logic issued_early; // before lane k or in its iteration
            logic by_system;
            logic ends; // a retirement of lane k ends the loop

            by_response[k] = response_valid && resp_match[k] && !immediate_valid;
            issued_early = |(early_lane & ~({(LANES + 1){1'b1}} << (k + 1)));
            by_immediate[k] = (mode != CHAIN_EARLY && immediate_valid) && issued_early &&
                (lanes[k].access && lanes[k].memory_front);
            // One system micro-op per cycle. WFI waits while this cycle
            // already carries branch information (gem5 isQuiesce).
            requests[k] = (mode != CHAIN_EARLY && instructions) && lanes[k].system &&
                !(lanes[k].system_before || (lanes[k].wfi && lanes[k].branch_before));
            by_system = requests[k] && (mode == CHAIN_FULL && answer_done);
            ends = !lanes[k].wrong && (lanes[k].changes_stream || lanes[k].last_record);
            pops[k] = lanes[k].occupied && (|{by_response[k], by_immediate[k], by_system,
                instructions && (|{lanes[k].discard, lanes[k].fault, lanes[k].done})});
            traps[k] = (lanes[k].occupied && !lanes[k].wrong) && (|{by_response[k] && response_fault,
                by_immediate[k] && immediate_fault, by_system && answer_exception, instructions && lanes[k].fault});
            steps[k] = (lanes[k].occupied && !ends) && (|{by_response[k] && (lanes[k].wrong || !response_fault),
                by_immediate[k] && !immediate_fault,
                by_system && !answer_stops,
                instructions && (lanes[k].discard || lanes[k].done)});
        end
        for (int k = 0; k <= LANES; k++) begin
            logic [LANES-1:0] older; // steps of the lanes older than k, high elsewhere

            for (int other = 0; other < LANES; other++) begin
                older[other] = other >= k || steps[other];
            end
            reaches[k] = enabled && (&older);
        end
        for (int k = 0; k < LANES; k++) begin
            result.pop[k] = reaches[k] && pops[k];
            result.commit[k] = reaches[k] && (pops[k] && !lanes[k].wrong);
            result.trap[k] = reaches[k] && traps[k];
            result.by_response[k] = reaches[k] && (lanes[k].occupied && by_response[k]);
            result.by_immediate[k] = reaches[k] && (lanes[k].occupied && by_immediate[k]);
            result.system[k] = reaches[k] && (lanes[k].occupied && requests[k]);
        end
        result.early = reaches & early_lane;
        return result;
    endfunction

    // Both memory_response.valid and memory_immediate are mutually exclusive
    // (lsq contract), giving four total outcomes so neither late LSQ answer
    // enters commit, issue planning or can_reserve before the final 4:1 select.
    localparam int OUTCOMES = 4;
    localparam int OUTCOME_NONE_NO_RESP = 0; // !imm_valid && !resp_valid
    localparam int OUTCOME_NONE_RESP = 1; // !imm_valid && resp_valid
    localparam int OUTCOME_ACCEPTED = 2; // imm_valid && !imm_fault (resp_valid == 0)
    localparam int OUTCOME_FAULTED = 3; // imm_valid && imm_fault (resp_valid == 0)

    logic interrupt_take; // gem5 takeInterrupt: no commit or issue this cycle
    logic interrupt_wait; // interrupt pending while device accesses remain: only lane 0 memory response pops
    logic wake_take; // a WFI sleep ends without an interrupt: refetch from arch_pc
    logic normal_enabled_r0; // commit loop enabled with resp_valid == 0
    logic normal_enabled_r1; // commit loop enabled with resp_valid == 1
    logic normal_enabled; // commit loop enabled in normal mode (independent of memory_idle / interrupt_pending)
    logic loop_enabled;
    chain_t early_chain_full_r0;
    chain_t early_chain_full_r1;
    chain_t early_chain_full;
    chain_t [OUTCOMES-1:0] request_choices_full;
    chain_t [OUTCOMES-1:0] final_choices_full;
    chain_t resp_only_chain_r1;
    chain_t resp_only_chain;
    chain_t early_chain;
    chain_t [OUTCOMES-1:0] request_choices;
    chain_t [OUTCOMES-1:0] final_choices;
    logic system_stops;

    assign system_stops = |{system_response.exception, system_response.redirect,
        system_response.suspend, system_response.halt};

    assign interrupt_take = interrupt_pending && memory_idle && pc_known && !halted;
    assign wake_take = sleeping && wake_pending && !interrupt_pending && !halted;
    // An interrupt that waits for device accesses lets only memory responses
    // commit; a taken interrupt stops commit. gem5's commit gate: commit does
    // not run while the head waits in the memory unit for its response.
    assign full_loop = !interrupt_pending || (memory_idle && !pc_known);
    assign interrupt_wait = interrupt_pending && !memory_idle && !halted && !wake_take;
    assign normal_enabled_r0 = !(wake_take || halted) &&
        !(lane[0].occupied && lane[0].in_memory && !lane_squashed[0]);
    assign normal_enabled_r1 = !(wake_take || halted) &&
        !(lane[0].occupied && lane[0].in_memory && !lane_squashed[0] && !lane_resp_match[0]);
    assign normal_enabled = resp_valid ? normal_enabled_r1 : normal_enabled_r0;
    assign loop_enabled = normal_enabled && !interrupt_take;

    // When full_loop is low (interrupt_wait), only a memory response can pop.
    // Because memory_response names at most one tag, only lane 0 can pop.
    always_comb begin
        logic resp0_r1;

        resp0_r1 = lane[0].occupied && lane_resp_match[0];
        resp_only_chain_r1 = '0;
        resp_only_chain_r1.pop[0] = resp0_r1;
        resp_only_chain_r1.commit[0] = resp0_r1 && !lane[0].wrong;
        resp_only_chain_r1.trap[0] = resp0_r1 && !lane[0].wrong && memory_response.fault;
        resp_only_chain_r1.by_response[0] = resp0_r1;
        resp_only_chain = resp_valid ? resp_only_chain_r1 : '0;
    end

    // Evaluate all three commit chains assuming full_loop = 1 (independent of
    // memory_idle, interrupt_pending, memory_request_ready and resp_valid),
    // then select at the output.
    always_comb begin
        early_chain_full_r0 = commit_chain(CHAIN_EARLY, lane, lane_resp_match, 1'b0, normal_enabled_r0, 1'b1,
            open_alone, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0);
        early_chain_full_r1 = commit_chain(CHAIN_EARLY, lane, lane_resp_match, 1'b1, normal_enabled_r1, 1'b1,
            open_r1, memory_response.fault, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0);
        early_chain_full = resp_valid ? early_chain_full_r1 : early_chain_full_r0;
        if (interrupt_take) begin
            early_chain = '0;
        end
        else if (interrupt_wait) begin
            early_chain = resp_only_chain;
        end
        else begin
            early_chain = early_chain_full;
        end
    end

    always_comb begin
        for (int outcome = 0; outcome < OUTCOMES; outcome++) begin
            logic o_resp;
            logic o_imm;
            logic o_en;

            o_resp = outcome == OUTCOME_NONE_RESP;
            o_imm = outcome == OUTCOME_ACCEPTED || outcome == OUTCOME_FAULTED;
            o_en = o_resp ? normal_enabled_r1 : normal_enabled_r0;
            request_choices_full[outcome] = commit_chain(CHAIN_REQUEST, lane, lane_resp_match, o_resp, o_en, 1'b1,
                o_resp ? open_r1 : open_alone, o_resp ? memory_response.fault : 1'b0,
                o_imm, outcome == OUTCOME_FAULTED, 1'b0, 1'b0, 1'b0);
            if (interrupt_take) begin
                request_choices[outcome] = '0;
            end
            else if (interrupt_wait) begin
                request_choices[outcome] = o_resp ? resp_only_chain_r1 : '0;
            end
            else begin
                request_choices[outcome] = request_choices_full[outcome];
            end
        end
    end

    always_comb begin
        for (int outcome = 0; outcome < OUTCOMES; outcome++) begin
            logic o_resp;
            logic o_imm;
            logic o_en;

            o_resp = outcome == OUTCOME_NONE_RESP;
            o_imm = outcome == OUTCOME_ACCEPTED || outcome == OUTCOME_FAULTED;
            o_en = o_resp ? normal_enabled_r1 : normal_enabled_r0;
            final_choices_full[outcome] = commit_chain(CHAIN_FULL, lane, lane_resp_match, o_resp, o_en, 1'b1,
                o_resp ? open_r1 : open_alone, o_resp ? memory_response.fault : 1'b0,
                o_imm, outcome == OUTCOME_FAULTED, system_response.done,
                system_response.exception, system_stops);
            if (interrupt_take) begin
                final_choices[outcome] = '0;
            end
            else if (interrupt_wait) begin
                final_choices[outcome] = o_resp ? resp_only_chain_r1 : '0;
            end
            else begin
                final_choices[outcome] = final_choices_full[outcome];
            end
        end
    end

    // Issue is planned for every popped count n before the loop has run, and
    // the plan needs to know whether the memory unit's front leaves early.
    // Separate r0 (resp_valid == 0) and r1 (resp_valid == 1) vectors keep
    // memory_response.valid off issue planning until the final outcome select.
    logic early_enable;
    logic [LANES:0] early_after_no_ready_r0;
    logic [LANES:0] early_after_no_ready_r1;
    logic [LANES:0] early_after_r0;
    logic [LANES:0] early_after_r1;
    logic [LANES:0] early_after; // [n]: meaningful when exactly n lanes pop without a stream change

    assign early_enable = memory_request_ready && early_possible_alone && !interrupt_take && !interrupt_wait;

    always_comb begin
        for (int n = 0; n <= LANES; n++) begin
            logic stopped_r0;
            logic stopped_r1;

            stopped_r0 = 1'b0;
            stopped_r1 = 1'b0;
            if (n > 0) begin
                stopped_r0 = !lane[n-1].wrong && (|{lane[n-1].last_record, lane[n-1].fault});
                stopped_r1 = stopped_r0 || (!lane[n-1].wrong && lane_resp_match[n-1] && memory_response.fault);
            end
            early_after_no_ready_r0[n] = normal_enabled_r0 &&
                ((|(open_alone & ~({(LANES + 1){1'b1}} << n))) || (open_alone[n] && !stopped_r0));
            early_after_no_ready_r1[n] = normal_enabled_r1 &&
                ((|(open_r1 & ~({(LANES + 1){1'b1}} << n))) ||
                (open_r1[n] && !stopped_r1));
            early_after_r0[n] = early_enable && early_after_no_ready_r0[n];
            early_after_r1[n] = early_enable && early_after_no_ready_r1[n];
            early_after[n] = resp_valid ? early_after_r1[n] : early_after_r0[n];
        end
    end

    // Early memory issue (gem5 executeMemRefInst from commit): the memory
    // unit's front enters the memory unit with its registered operands.
    assign early_issue = memory_request_ready && early_possible_alone && |early_chain.early;

    always_comb begin
        memory_request.valid = early_issue;
        memory_request.tag = memory_head.tag;
        memory_request.stream = stream;
        memory_request.store = memory_head.store;
        memory_request.size = memory_head.size;
        memory_request.load_unsigned = memory_head.load_unsigned;
        memory_request.base = memory_operands[0];
        memory_request.offset = '0; // the operand queue has added it
        memory_request.store_data = memory_operands[1];
    end

    // gem5 pushes the request in the loop iteration of its early issue. A
    // response popped in an earlier iteration has left the memory unit by
    // then; one popped later is still in its queues when the request is
    // placed. The first set bit of early_chain.early precedes by_response[k]
    // iff some bit below k of early_chain.early is set.
    always_comb begin
        logic any_resp;
        logic early_before_resp;

        any_resp = |early_chain.by_response;
        early_before_resp = 1'b0;
        for (int k = 1; k < LANES; k++) begin
            if (early_chain.by_response[k]) begin
                early_before_resp = |(early_chain.early & ~({(LANES + 1){1'b1}} << k));
            end
        end
        memory_request_first = any_resp ? early_before_resp : (|early_chain.early);
    end

    // The early issue takes the first open lane, so the squashed accesses ahead
    // of that lane are gone when the request is placed, and one behind a
    // wrong-path micro-op of another unit still holds its place.
    always_comb begin
        logic opened;

        opened = 1'b0;
        memory_request_drop = '0;
        for (int k = 0; k < LANES; k++) begin
            opened = opened || open_alone[k];
            memory_request_drop = memory_request_drop + ($clog2(LSQ_TRANSFERS+1))'(lane_squashed[k] && !opened);
        end
    end

    // The current-stream lanes are consecutive, so the records of a cycle come
    // from the COMMIT_LIMIT oldest current-stream entries, one per bank.
    // Everything below is indexed by bank; first_bank holds the older record.
    logic first_bank;
    logic [BANKS-1:0][LANES-1:0] record_lane; // one-hot: the window lane of the bank's record
    logic [BANKS-1:0][FU_COUNT-1:0] record_front; // the record's micro-op is at the front of the unit
    word_t [BANKS-1:0] record_value; // its unit's result, zero without one
    branch_outcome_t [BANKS-1:0] record_outcome;

    assign first_bank = current_tag[0];

    always_comb begin
        for (int bank = 0; bank < BANKS; bank++) begin
            branch_outcome_t unit_outcomes;

            if (first_bank == 1'(bank)) begin
                record_lane[bank] = oldest_current;
            end
            else begin
                record_lane[bank] = COMMIT_LIMIT > 1 ? oldest_current << 1 : '0;
            end
            record_value[bank] = '0;
            unit_outcomes = '0;
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                record_front[bank][unit] = unit_stalled[unit] && unit_front[unit] == record_tag[bank];
                if (record_front[bank][unit]) begin
                    record_value[bank] = record_value[bank] | front_value[unit];
                end
            end
            for (int unit = 0; unit < INT_UNITS; unit++) begin
                if (record_front[bank][unit]) begin
                    unit_outcomes = unit_outcomes | front_outcome[unit];
                end
            end
            if (integer_kind(record_meta[bank].kind)) begin
                record_outcome[bank] = unit_outcomes;
            end
            else begin
                record_outcome[bank].next_pc = sequential_pc(record_entry[bank].pc, record_entry[bank].compressed);
                record_outcome[bank].taken = 1'b0;
                record_outcome[bank].reason = record_meta[bank].predicted_taken ? BRANCH_BAD_PREDICTION : BRANCH_NONE;
            end
        end
    end

    (* max_fanout = 24 *) logic imm_valid;
    (* max_fanout = 24 *) logic imm_fault;

    // The access that can commit this cycle. memory_immediate and
    // memory_response are never valid together.
    memory_response_t access;

    assign access = imm_valid ? memory_immediate : memory_response;

    // The first current-stream system micro-op in the window is the only one
    // that can reach the system unit this cycle. The loop reaches it only as
    // one of the two possible records.
    //
    // gem5 executes a system micro-op after the older micro-ops of the same
    // commit loop have written their registers, so its rs1 is the older
    // record's value if that record retires a write to rs1 this cycle, else the
    // register file's. The loop that decides it stops behind system_request, so
    // what retires in it is older.
    logic first_is_system;
    logic system_bank;
    entry_t system_entry;
    entry_t older_entry; // the older record, read when system_entry is the younger one
    logic older_retires; // when system_request.valid is high, the older record always retired

    logic [OUTCOMES-1:0] request_valid_choices;
    (* keep = "true" *) logic [2:0] request_valid_imm; // 0=no_imm, 1=imm_ok, 2=imm_fault
    logic request_valid;

    always_comb begin
        for (int outcome = 0; outcome < OUTCOMES; outcome++) begin
            request_valid_choices[outcome] = |request_choices[outcome].system;
        end
        request_valid_imm[0] = resp_valid ?
            request_valid_choices[OUTCOME_NONE_RESP] : request_valid_choices[OUTCOME_NONE_NO_RESP];
        request_valid_imm[1] = request_valid_choices[OUTCOME_ACCEPTED];
        request_valid_imm[2] = request_valid_choices[OUTCOME_FAULTED];
        request_valid = imm_valid ?
            (imm_fault ? request_valid_imm[2] : request_valid_imm[1]) : request_valid_imm[0];
    end

    assign first_is_system = record_meta[first_bank].system;
    assign system_bank = (COMMIT_LIMIT > 1 && !first_is_system) ? !first_bank : first_bank;
    assign system_entry = record_entry[system_bank];
    assign older_entry = record_entry[first_bank];
    // Whenever system_request.valid is high for the second record (!first_is_system),
    // the commit loop stepped past the first current-stream record, so it retired
    // without trapping. This severs retired_before and csr_file from memory_immediate.
    assign older_retires = COMMIT_LIMIT > 1 && !first_is_system;
    assign retired_before = RETIRE_W'(older_retires);

    // Keep late memory_immediate.load_value on one final 2:1 mux for
    // system_request.operand so it does not chain behind the operand select.
    word_t system_base_operand;
    logic older_is_load_rs1;

    always_comb begin
        logic reads_older; // rs1 is the older record's rd
        logic older_imm_load;

        system_request.valid = request_valid;
        system_request.kind = record_meta[system_bank].kind;
        system_request.pc = system_entry.pc;
        system_request.instruction = system_entry.instruction;
        system_request.compressed = system_entry.compressed;
        system_request.csr_op = system_entry.csr_op;
        system_request.csr_read = system_entry.csr_read;
        system_request.csr_write = system_entry.csr_write;
        system_request.csr_address = record_meta[system_bank].csr_address;
        system_request.csr_legal = record_meta[system_bank].csr_legal;
        // Whether the older record retires, and a load's value, settle last.
        reads_older = (!system_entry.csr_immediate && system_entry.read_rs1) &&
            (older_entry.write_rd && older_entry.rd == system_entry.rs1);
        older_is_load_rs1 = reads_older && older_retires && older_entry.kind == KIND_LOAD;
        if (reads_older && older_retires) begin
            system_base_operand = older_entry.kind == KIND_LOAD ?
                memory_response.load_value : record_value[first_bank];
        end
        else if (system_entry.csr_immediate) begin
            system_base_operand = {27'b0, system_entry.imm[4:0]};
        end
        else if (!system_entry.read_rs1) begin
            system_base_operand = '0;
        end
        else begin
            system_base_operand = registers_if.read_data[SYSTEM_READ_PORT];
        end
        older_imm_load = older_is_load_rs1 && imm_valid;
        system_request.operand = older_imm_load ? memory_immediate.load_value : system_base_operand;
    end

    // What each record does apart from the memory unit's answer.
    logic [BANKS-1:0] record_access; // a load or store: traps with the answer's fault
    logic [BANKS-1:0] record_system;
    logic [BANKS-1:0] record_traps_alone; // traps whatever the memory unit answers
    branch_reason_t [BANKS-1:0] record_trap_reason;
    branch_reason_t [BANKS-1:0] record_retire_reason;

    always_comb begin
        for (int bank = 0; bank < BANKS; bank++) begin
            entry_t info;
            record_meta_t meta;

            info = record_entry[bank];
            meta = record_meta[bank];
            record_access[bank] = memory_kind(meta.kind);
            record_system[bank] = meta.system;
            record_traps_alone[bank] = meta.kind == KIND_FAULT || (meta.system && system_response.exception);

            // gem5 tryToBranch with a fault: a serialize-after micro-op forces
            // the stream change (gem5's isFault() is the fetch fault only,
            // which never has serialize_after); otherwise a taken prediction
            // of the handler address counts as correct.
            if (meta.serialize_after || !meta.predicted_taken) begin
                record_trap_reason[bank] = BRANCH_UNPREDICTED;
            end
            else if (meta.pred_hits_trap) begin
                record_trap_reason[bank] = BRANCH_CORRECT;
            end
            else begin
                record_trap_reason[bank] = BRANCH_BAD_TARGET;
            end
            if (meta.system && system_response.halt) begin
                record_retire_reason[bank] = BRANCH_HALT;
            end
            else if (meta.system && system_response.suspend) begin
                record_retire_reason[bank] = BRANCH_SUSPEND;
            end
            else if (meta.serialize_after || (meta.system && system_response.redirect)) begin
                record_retire_reason[bank] = BRANCH_UNPREDICTED;
            end
            else begin
                record_retire_reason[bank] = record_outcome[bank].reason;
            end
        end
    end

    // What the rest of execute needs of the commit decision, evaluated for
    // each outcome of memory_immediate. A stream change, suspend or halt ends
    // the commit loop, so it comes from the youngest record of the cycle.
    typedef struct packed {
        logic [LANES-1:0] leaves; // lane k leaves the in-flight queue: a prefix
        logic [LANES:0] popped; // one-hot: lanes 0..n-1 and no others leave
        logic [LANES:0] issues; // popped, zero if a record changes stream
        logic changes_stream;
        logic [BANKS-1:0] commits; // the bank's record is produced: retirement or trap entry
        logic [BANKS-1:0] traps;
        logic [BANKS-1:0] branches; // the bank's record is produced and has branch information
        logic load_retires;
        logic memory_commit;
        logic memory_discard;
        logic [RETIRE_W-1:0] retired;
    } decision_t;

    logic [BANKS-1:0][LANES:0] record_within; // [bank][n]: the bank's record is one of lanes 0..n-1
    logic [OUTCOMES-1:0][LANES:0] changed_by_outcome; // [o][n]: one of lanes 0..n-1 changes stream
    logic [LANES:0] changed_resp_only_r1;
    decision_t [OUTCOMES-1:0] decision_choices_full;
    decision_t decision_resp_only_r1;
    decision_t decision_resp_only;
    decision_t decision_no_pop;
    decision_t decision_int_take;
    decision_t [OUTCOMES-1:0] decision_choices;
    decision_t decision;
    (* max_fanout = 24 *) logic [1:0] outcome_sel;
    localparam int POP_COUNT_W = $clog2(LANES + 1);
    logic [OUTCOMES-1:0][POP_COUNT_W-1:0] pop_count_choices;
    logic [OUTCOMES-1:0] changes_stream_choices;
    (* keep = "true" *) logic [POP_COUNT_W-1:0] pop_count_no_imm;
    (* keep = "true" *) logic [POP_COUNT_W-1:0] pop_count_imm_ok;
    (* keep = "true" *) logic [POP_COUNT_W-1:0] pop_count_imm_fault;
    (* keep = "true" *) logic changes_stream_no_imm;
    (* keep = "true" *) logic changes_stream_imm_ok;
    (* keep = "true" *) logic changes_stream_imm_fault;
    (* max_fanout = 20 *) logic [POP_COUNT_W-1:0] pop_count_sel;
    logic changes_stream_sel;

    assign imm_valid = early_issue && memory_immediate.valid;
    assign imm_fault = memory_immediate.fault;
    assign outcome_sel = imm_valid ? (imm_fault ? 2'd3 : 2'd2) : {1'b0, resp_valid};

    always_comb begin
        logic [BANKS-1:0] resp_trapped;
        logic [BANKS-1:0] resp_changes;
        logic [LANES+1:0] resp_prefix;
        logic resp_retires_load;

        for (int bank = 0; bank < BANKS; bank++) begin
            for (int n = 0; n <= LANES; n++) begin
                record_within[bank][n] = |(record_lane[bank] & ~({LANES{1'b1}} << n));
            end
        end
        // Full-loop decisions (independent of memory_idle, interrupt_pending,
        // memory_response.valid and memory_immediate).
        for (int outcome = 0; outcome < OUTCOMES; outcome++) begin
            chain_t loop;
            logic o_resp;
            logic o_imm;
            logic access_fault;
            logic [BANKS-1:0] trapped; // the bank's record traps if it is produced
            logic [BANKS-1:0] changes; // the bank's record changes stream if it is produced
            logic [LANES+1:0] prefix; // prefix[n]: lanes 0..n-1 leave
            logic [LANES:0] changed; // one of lanes 0..n-1 changes stream
            logic [LANES-1:0] answered; // lanes popped through the memory unit's answer
            logic answer_retires_load; // unless the loop discards the lane or does not get to it

            o_resp = outcome == OUTCOME_NONE_RESP;
            o_imm = outcome == OUTCOME_ACCEPTED || outcome == OUTCOME_FAULTED;
            loop = final_choices_full[outcome];
            access_fault = o_resp ? memory_response.fault : (outcome == OUTCOME_FAULTED);
            for (int bank = 0; bank < BANKS; bank++) begin
                trapped[bank] = record_traps_alone[bank] || (record_access[bank] && access_fault);
                changes[bank] = trapped[bank] ? branch_changes_stream(record_trap_reason[bank]) :
                    branch_changes_stream(record_retire_reason[bank]);
                decision_choices_full[outcome].commits[bank] = |(loop.commit & record_lane[bank]);
                decision_choices_full[outcome].traps[bank] = decision_choices_full[outcome].commits[bank] &&
                    trapped[bank];
                decision_choices_full[outcome].branches[bank] = decision_choices_full[outcome].commits[bank] &&
                    (trapped[bank] || record_retire_reason[bank] != BRANCH_NONE);
            end
            prefix = {1'b0, loop.pop, 1'b1};
            for (int n = 0; n <= LANES; n++) begin
                changed[n] = (changes[0] && record_within[0][n]) || (changes[1] && record_within[1][n]);
                changed_by_outcome[outcome][n] = changed[n];
                decision_choices_full[outcome].popped[n] = prefix[n] && !prefix[n + 1];
                decision_choices_full[outcome].issues[n] = prefix[n] && !prefix[n + 1] && !changed[n];
            end
            answered = loop.by_response | loop.by_immediate;
            decision_choices_full[outcome].leaves = loop.pop;
            decision_choices_full[outcome].changes_stream = |(decision_choices_full[outcome].commits & changes);
            answer_retires_load = !access_fault &&
                !(o_imm ? memory_head.store : memory_response.store);
            decision_choices_full[outcome].load_retires = |(answered & loop.commit & {LANES{answer_retires_load}});
            decision_choices_full[outcome].memory_commit = |(answered & loop.commit);
            decision_choices_full[outcome].memory_discard = |(answered & ~loop.commit);
            decision_choices_full[outcome].retired =
                RETIRE_W'(decision_choices_full[outcome].commits[0] && !trapped[0]) +
                RETIRE_W'(decision_choices_full[outcome].commits[1] && !trapped[1]);
        end

        // Interrupt-wait (resp_only_chain) and interrupt-take decisions.
        decision_int_take = '0;
        decision_int_take.popped[0] = 1'b1;
        decision_no_pop = '0;
        decision_no_pop.popped[0] = 1'b1;
        decision_no_pop.issues[0] = 1'b1;

        decision_resp_only_r1 = '0;
        for (int bank = 0; bank < BANKS; bank++) begin
            resp_trapped[bank] = record_traps_alone[bank] || (record_access[bank] && memory_response.fault);
            resp_changes[bank] = resp_trapped[bank] ? branch_changes_stream(record_trap_reason[bank]) :
                branch_changes_stream(record_retire_reason[bank]);
            decision_resp_only_r1.commits[bank] = |(resp_only_chain_r1.commit & record_lane[bank]);
            decision_resp_only_r1.traps[bank] = decision_resp_only_r1.commits[bank] && resp_trapped[bank];
            decision_resp_only_r1.branches[bank] = decision_resp_only_r1.commits[bank] &&
                (resp_trapped[bank] || record_retire_reason[bank] != BRANCH_NONE);
        end
        resp_prefix = {1'b0, resp_only_chain_r1.pop, 1'b1};
        for (int n = 0; n <= LANES; n++) begin
            changed_resp_only_r1[n] = (resp_changes[0] && record_within[0][n]) ||
                (resp_changes[1] && record_within[1][n]);
            decision_resp_only_r1.popped[n] = resp_prefix[n] && !resp_prefix[n + 1];
            decision_resp_only_r1.issues[n] = resp_prefix[n] && !resp_prefix[n + 1] && !changed_resp_only_r1[n];
        end
        decision_resp_only_r1.leaves = resp_only_chain_r1.pop;
        decision_resp_only_r1.changes_stream = |(decision_resp_only_r1.commits & resp_changes);
        resp_retires_load = !memory_response.fault && !memory_response.store;
        decision_resp_only_r1.load_retires = |(resp_only_chain_r1.by_response & resp_only_chain_r1.commit &
            {LANES{resp_retires_load}});
        decision_resp_only_r1.memory_commit = |(resp_only_chain_r1.by_response & resp_only_chain_r1.commit);
        decision_resp_only_r1.memory_discard = |(resp_only_chain_r1.by_response & ~resp_only_chain_r1.commit);
        decision_resp_only_r1.retired =
            RETIRE_W'(decision_resp_only_r1.commits[0] && !resp_trapped[0]) +
            RETIRE_W'(decision_resp_only_r1.commits[1] && !resp_trapped[1]);
        decision_resp_only = resp_valid ? decision_resp_only_r1 : decision_no_pop;

        for (int outcome = 0; outcome < OUTCOMES; outcome++) begin
            if (interrupt_take) begin
                decision_choices[outcome] = decision_int_take;
            end
            else if (interrupt_wait) begin
                decision_choices[outcome] = (outcome == OUTCOME_NONE_RESP) ?
                    decision_resp_only_r1 : decision_no_pop;
            end
            else begin
                decision_choices[outcome] = decision_choices_full[outcome];
            end
            pop_count_choices[outcome] = '0;
            for (int n = 0; n <= LANES; n++) begin
                if (decision_choices[outcome].popped[n]) begin
                    pop_count_choices[outcome] = pop_count_choices[outcome] | POP_COUNT_W'(n);
                end
            end
            changes_stream_choices[outcome] = decision_choices[outcome].changes_stream;
        end
        decision = decision_choices[outcome_sel];
        pop_count_no_imm = resp_valid ? pop_count_choices[OUTCOME_NONE_RESP] : pop_count_choices[OUTCOME_NONE_NO_RESP];
        pop_count_imm_ok = pop_count_choices[OUTCOME_ACCEPTED];
        pop_count_imm_fault = pop_count_choices[OUTCOME_FAULTED];
        pop_count_sel = imm_valid ? (imm_fault ? pop_count_imm_fault : pop_count_imm_ok) : pop_count_no_imm;
        changes_stream_no_imm = resp_valid ?
            changes_stream_choices[OUTCOME_NONE_RESP] : changes_stream_choices[OUTCOME_NONE_NO_RESP];
        changes_stream_imm_ok = changes_stream_choices[OUTCOME_ACCEPTED];
        changes_stream_imm_fault = changes_stream_choices[OUTCOME_FAULTED];
        changes_stream_sel = imm_valid ?
            (imm_fault ? changes_stream_imm_fault : changes_stream_imm_ok) : changes_stream_no_imm;
    end

    word_t [BANKS-1:0] record_base_rd_value; // load(response) or unit result before CSR and immediate selects
    word_t [COMMIT_LIMIT-1:0] port_base_rd_value;
    commit_record_t [BANKS-1:0] record; // valid aside
    branch_t [BANKS-1:0] record_branch;
    trap_request_t [BANKS-1:0] record_trap;
    logic stream_change_now;
    stream_t next_stream;

    // Each record, trap request and branch as it is if the micro-op commits.
    // A committing micro-op pops through the path its kind names (an access:
    // the memory unit's answer, a system micro-op: the system unit's), so these
    // follow from its registers and those answers without the commit loop.
    // Whether the record traps is known last, so it only selects.
    always_comb begin
        for (int bank = 0; bank < BANKS; bank++) begin
            entry_t info;
            logic redirects; // the system unit names the next PC
            logic trapped;
            logic changes;
            logic [7:0] cause;
            word_t tval;
            word_t target;

            info = record_entry[bank];
            redirects = info.system && system_response.redirect;
            trapped = record_traps_alone[bank] || (record_access[bank] && access.fault);
            changes = trapped ? branch_changes_stream(record_trap_reason[bank]) :
                branch_changes_stream(record_retire_reason[bank]);
            if (record_access[bank]) begin
                cause = access.fault_cause;
                tval = access.address;
            end
            else if (info.kind == KIND_FAULT) begin
                cause = info.fault_cause;
                tval = info.imm;
            end
            else begin
                cause = system_response.cause;
                tval = system_response.tval;
            end
            if (trapped) begin
                target = trap_target;
            end
            else begin
                target = redirects ? system_response.target : record_outcome[bank].next_pc;
            end

            record[bank].valid = 1'b0;
            record[bank].pc = info.pc;
            record[bank].instruction = info.instruction;
            record[bank].pc_after = target;
            record[bank].trap = trapped;
            record[bank].cause = trapped ? {24'b0, cause} : '0;
            record[bank].write_rd = info.write_rd && !trapped;
            record[bank].rd = info.rd;
            if (info.kind == KIND_LOAD) begin
                record_base_rd_value[bank] = memory_response.load_value;
            end
            else begin
                record_base_rd_value[bank] = record_value[bank];
            end
            if (info.kind == KIND_LOAD && imm_valid) begin
                record[bank].rd_value = memory_immediate.load_value;
            end
            else if (info.kind == KIND_CSR) begin
                record[bank].rd_value = system_response.value;
            end
            else begin
                record[bank].rd_value = record_base_rd_value[bank];
            end
            record[bank].memory = record_access[bank] && !trapped;
            record[bank].memory_address = access.address;
            record[bank].read_mask = access.read_mask;
            record[bank].write_mask = access.write_mask;
            record[bank].read_value = access.read_value;
            record[bank].write_value = access.write_value;
            record[bank].halt = (info.system && system_response.halt) && !trapped;

            record_trap[bank].valid = 1'b0;
            record_trap[bank].interrupt = 1'b0;
            record_trap[bank].cause = cause;
            record_trap[bank].pc = info.pc;
            record_trap[bank].tval = tval;

            record_branch[bank].reason = trapped ? record_trap_reason[bank] : record_retire_reason[bank];
            record_branch[bank].new_stream = stream + stream_t'(changes);
            record_branch[bank].new_prediction = info.prediction;
            record_branch[bank].target = target;
            record_branch[bank].valid_instruction = !(info.kind == KIND_FAULT && info.any_unit);
            record_branch[bank].tried_predict = info.tried_predict;
            record_branch[bank].pc = info.pc;
            record_branch[bank].compressed = info.compressed;
            record_branch[bank].conditional = info.kind == KIND_BRANCH;
            record_branch[bank].indirect = info.kind == KIND_JALR;
            record_branch[bank].is_call = info.is_call;
            record_branch[bank].is_return = info.is_return;
            record_branch[bank].taken = trapped || (info.serialize_after || redirects || record_outcome[bank].taken);
            record_branch[bank].predictor_id = info.predictor_id;
        end
    end

    logic commit_suspend;
    logic commit_halt;

    always_comb begin
        commit_suspend = 1'b0;
        commit_halt = 1'b0;
        for (int bank = 0; bank < BANKS; bank++) begin
            if (decision.commits[bank] && !decision.traps[bank]) begin
                commit_suspend = commit_suspend || record_retire_reason[bank] == BRANCH_SUSPEND;
                commit_halt = commit_halt || record_retire_reason[bank] == BRANCH_HALT;
            end
        end
    end

    // Records in program order, then the branch of the youngest record that
    // has one (gem5 lets a later branch overwrite an earlier one). A record's
    // fields are meaningful only with its valid, its destination only with
    // write_rd and its memory fields only with memory.
    (* keep = "true" *) logic commit_branch_valid_no_imm;
    (* keep = "true" *) logic commit_branch_valid_imm_ok;
    (* keep = "true" *) logic commit_branch_valid_imm_fault;
    (* keep = "true" *) logic commit_branch_bank_no_imm;
    (* keep = "true" *) logic commit_branch_bank_imm_ok;
    (* keep = "true" *) logic commit_branch_bank_imm_fault;
    (* keep = "true" *) logic [2:0] trap_valid_imm; // 0=no_imm, 1=imm_ok, 2=imm_fault
    (* keep = "true" *) logic [2:0] trap_bank_imm;
    (* keep = "true" *) logic [2:0][RETIRE_W-1:0] retire_count_imm;
    (* keep = "true" *) logic [2:0][COMMIT_LIMIT-1:0] commit_valid_imm;
    (* max_fanout = 24 *) logic trap_valid_fast;
    (* max_fanout = 16 *) logic trap_bank_fast;
    (* max_fanout = 16 *) logic commit_branch_valid;
    (* max_fanout = 16 *) logic commit_branch_bank;

    always_comb begin
        logic [OUTCOMES-1:0] commit_branch_valid_choices;
        logic [OUTCOMES-1:0] commit_branch_bank_choices;
        logic [OUTCOMES-1:0] trap_v_choices;
        logic [OUTCOMES-1:0] trap_b_choices;

        commits = '0;
        for (int slot = 0; slot < COMMIT_LIMIT; slot++) begin
            logic bank;

            bank = slot == 0 ? first_bank : !first_bank;
            commit_valid_imm[0][slot] = resp_valid ?
                decision_choices[OUTCOME_NONE_RESP].commits[bank] :
                decision_choices[OUTCOME_NONE_NO_RESP].commits[bank];
            commit_valid_imm[1][slot] = decision_choices[OUTCOME_ACCEPTED].commits[bank];
            commit_valid_imm[2][slot] = decision_choices[OUTCOME_FAULTED].commits[bank];
            commits[slot] = record[bank];
            commits[slot].valid = imm_valid ?
                (imm_fault ? commit_valid_imm[2][slot] : commit_valid_imm[1][slot]) :
                commit_valid_imm[0][slot];
        end
        retire_count_imm[0] = resp_valid ?
            decision_choices[OUTCOME_NONE_RESP].retired :
            decision_choices[OUTCOME_NONE_NO_RESP].retired;
        retire_count_imm[1] = decision_choices[OUTCOME_ACCEPTED].retired;
        retire_count_imm[2] = decision_choices[OUTCOME_FAULTED].retired;
        retire_count = imm_valid ?
            (imm_fault ? retire_count_imm[2] : retire_count_imm[1]) :
            retire_count_imm[0];
        for (int o = 0; o < OUTCOMES; o++) begin
            trap_v_choices[o] = |decision_choices[o].traps;
            trap_b_choices[o] = decision_choices[o].traps[1];
        end
        trap_valid_imm[0] = interrupt_take ||
            (resp_valid ? trap_v_choices[OUTCOME_NONE_RESP] : trap_v_choices[OUTCOME_NONE_NO_RESP]);
        trap_valid_imm[1] = interrupt_take || trap_v_choices[OUTCOME_ACCEPTED];
        trap_valid_imm[2] = interrupt_take || trap_v_choices[OUTCOME_FAULTED];
        trap_bank_imm[0] = resp_valid ? trap_b_choices[OUTCOME_NONE_RESP] : trap_b_choices[OUTCOME_NONE_NO_RESP];
        trap_bank_imm[1] = trap_b_choices[OUTCOME_ACCEPTED];
        trap_bank_imm[2] = trap_b_choices[OUTCOME_FAULTED];
        trap_valid_fast = imm_valid ?
            (imm_fault ? trap_valid_imm[2] : trap_valid_imm[1]) : trap_valid_imm[0];
        trap_bank_fast = imm_valid ?
            (imm_fault ? trap_bank_imm[2] : trap_bank_imm[1]) : trap_bank_imm[0];
        trap = record_trap[trap_bank_fast];
        trap.valid = trap_valid_fast;
        if (interrupt_take) begin
            commits[0] = '0;
            commits[0].valid = 1'b1;
            commits[0].pc = arch_pc;
            commits[0].pc_after = trap_target;
            commits[0].trap = 1'b1;
            commits[0].cause = {1'b1, 23'b0, interrupt_cause};
            trap.interrupt = 1'b1;
            trap.cause = interrupt_cause;
            trap.pc = arch_pc;
            trap.tval = '0;
        end
        for (int o = 0; o < OUTCOMES; o++) begin
            commit_branch_bank_choices[o] = first_bank ^ decision_choices[o].branches[!first_bank];
            commit_branch_valid_choices[o] = |decision_choices[o].branches;
        end
        commit_branch_bank_no_imm = resp_valid ?
            commit_branch_bank_choices[OUTCOME_NONE_RESP] : commit_branch_bank_choices[OUTCOME_NONE_NO_RESP];
        commit_branch_bank_imm_ok = commit_branch_bank_choices[OUTCOME_ACCEPTED];
        commit_branch_bank_imm_fault = commit_branch_bank_choices[OUTCOME_FAULTED];
        commit_branch_valid_no_imm = resp_valid ?
            commit_branch_valid_choices[OUTCOME_NONE_RESP] : commit_branch_valid_choices[OUTCOME_NONE_NO_RESP];
        commit_branch_valid_imm_ok = commit_branch_valid_choices[OUTCOME_ACCEPTED];
        commit_branch_valid_imm_fault = commit_branch_valid_choices[OUTCOME_FAULTED];
        commit_branch_bank = imm_valid ?
            (imm_fault ? commit_branch_bank_imm_fault : commit_branch_bank_imm_ok) : commit_branch_bank_no_imm;
        commit_branch_valid = imm_valid ?
            (imm_fault ? commit_branch_valid_imm_fault : commit_branch_valid_imm_ok) : commit_branch_valid_no_imm;
    end

    assign stream_change_now = interrupt_take || wake_take || changes_stream_sel;
    assign next_stream = stream + stream_t'(stream_change_now);
    assign flush_units = stream_change_now;

    assign memory_commit = decision.memory_commit;
    assign memory_discard = decision.memory_discard;

    // Squashed accesses are older than the access memory_response or
    // memory_immediate shows, so the pops ahead of that access, which every
    // outcome shares, decide the drop.
    always_comb begin
        memory_drop = '0;
        for (int k = 0; k < LANES; k++) begin
            memory_drop = memory_drop +
                ($clog2(LSQ_TRANSFERS+1))'(final_choices[OUTCOME_NONE_NO_RESP].pop[k] && lane_squashed[k]);
        end
    end

    assign memory_response_commit = resp_valid && decision_choices[OUTCOME_NONE_RESP].memory_commit;
    assign memory_response_discard = resp_valid && decision_choices[OUTCOME_NONE_RESP].memory_discard;

    // commit_bus carries a committing load's value to the operands still
    // waiting on it; every reader takes tag and value only with valid.
    always_comb begin
        commit_bus.valid = decision.load_retires;
        commit_bus.tag = imm_valid ? memory_head.tag : memory_response.tag;
        commit_bus.value = access.load_value;
    end

    // Commit's effect on issue. What issue needs from commit is computed for
    // every popped count n from registers, and the decision selects it; the
    // commit loop reaches issue through a select only.
    logic [LANES:0][FU_COUNT-1:0] complete_after; // unit fronts that leave when lanes 0..n-1 pop
    logic [LANES-1:0] barrier_lane; // one-hot or zero: lane k is the youngest FENCE in flight
    logic [LANES:0][ISSUE_LIMIT-1:0] room_after; // candidate j still fits in the in-flight queue
    logic barrier_popped;

    // A popped lane leaves its unit's front. An access at the memory unit's
    // front pops only with its early issue, which completes that front.
    always_comb begin
        for (int n = 0; n <= LANES; n++) begin
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                complete_after[n][unit] = unit_stalled[unit] && unit_front_dist[unit] < tag_t'(n);
            end
            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                room_after[n][j] = n > j || count < COUNT_W'(DEPTH + n - j);
            end
        end
        for (int n = 0; n < LANES; n++) begin
            barrier_lane[n] = barrier_valid && lane_tag[n] == barrier_tag;
        end
    end

    (* keep = "true" *) logic [2:0][FU_COUNT-1:0] unit_complete_imm; // 0=no_imm, 1=imm_ok, 2=imm_fault

    always_comb begin
        for (int unit = 0; unit < FU_COUNT; unit++) begin
            logic mem_early;

            mem_early = (unit == FU_MEM_INDEX) && early_issue;
            unit_complete_imm[0][unit] = complete_after[pop_count_no_imm][unit] || mem_early;
            unit_complete_imm[1][unit] = complete_after[pop_count_imm_ok][unit] || mem_early;
            unit_complete_imm[2][unit] = complete_after[pop_count_imm_fault][unit] || mem_early;
            unit_complete[unit] = imm_valid ?
                (imm_fault ? unit_complete_imm[2][unit] : unit_complete_imm[1][unit]) :
                unit_complete_imm[0][unit];
        end
        barrier_popped = |(decision.leaves & barrier_lane);
    end

    (* keep = "true" *) logic [COMMIT_LIMIT-1:0] reg_we_no_imm;
    (* keep = "true" *) logic [COMMIT_LIMIT-1:0] reg_we_imm_ok;
    (* keep = "true" *) logic [COMMIT_LIMIT-1:0] reg_we_imm_fault;
    (* max_fanout = 16 *) logic [COMMIT_LIMIT-1:0] reg_we;

    always_comb begin
        for (int port = 0; port < COMMIT_LIMIT; port++) begin
            logic bank;
            logic port_writes_nz;
            logic [OUTCOMES-1:0] port_we_full;
            logic port_we_resp;
            logic port_is_imm_load;
            logic port_is_csr;

            bank = port == 0 ? first_bank : !first_bank;
            port_writes_nz = record_meta[bank].write_rd && record_meta[bank].rd_nz;
            for (int o = 0; o < OUTCOMES; o++) begin
                port_we_full[o] = decision_choices_full[o].commits[bank] &&
                    !decision_choices_full[o].traps[bank] && port_writes_nz;
            end
            port_we_resp = decision_resp_only.commits[bank] &&
                !decision_resp_only.traps[bank] && port_writes_nz;
            reg_we_no_imm[port] = interrupt_take ? 1'b0 :
                (interrupt_wait ? port_we_resp :
                    (resp_valid ? port_we_full[OUTCOME_NONE_RESP] : port_we_full[OUTCOME_NONE_NO_RESP]));
            reg_we_imm_ok[port] = interrupt_take ? 1'b0 :
                (interrupt_wait ? port_we_resp : port_we_full[OUTCOME_ACCEPTED]);
            reg_we_imm_fault[port] = interrupt_take ? 1'b0 :
                (interrupt_wait ? port_we_resp : port_we_full[OUTCOME_FAULTED]);
            reg_we[port] = imm_valid ?
                (imm_fault ? reg_we_imm_fault[port] : reg_we_imm_ok[port]) : reg_we_no_imm[port];
            port_base_rd_value[port] = record_base_rd_value[bank];
            port_is_imm_load = record_entry[bank].kind == KIND_LOAD && imm_valid;
            port_is_csr = record_entry[bank].kind == KIND_CSR;
            // interrupt_take clears reg_we, so address and data come straight
            // from record_entry and the pre-selected base value.
            registers_if.write_enable[port] = reg_we[port];
            registers_if.write_address[port] = record_entry[bank].rd;
            registers_if.write_data[port] = port_is_imm_load ? memory_immediate.load_value :
                (port_is_csr ? system_response.value : port_base_rd_value[port]);
        end
    end

    // Input buffer. A stream change empties it, and decode sends what is left
    // of older streams before the first micro-op of the current one, so every
    // group behind a current-stream micro-op holds another.
    logic input_flush; // discard every buffered group this cycle
    logic group_in_present;
    (* max_fanout = 16 *) logic [WIDTH-1:0] group_in_current;
    buffer_row_t tail_after; // stored_tail after this cycle's arrival
    logic buffer_full; // with group_in
    tag_t [ISSUE_LIMIT-1:0] issue_tag;

    assign input_flush = decision.changes_stream || flush_pending || halted;

    always_comb begin
        group_in_present = 1'b0;
        for (int i = 0; i < WIDTH; i++) begin
            group_in_present = group_in_present || group_in[i].valid;
            group_in_current[i] = group_in[i].valid && group_in[i].stream == stream;
        end
        tail_after = stored_tail + buffer_row_t'(group_in_present);
        buffer_full = tail_after - stored_head == buffer_row_t'(BUFFER);
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            issue_tag[j] = tail + tag_t'(j);
        end
    end

    // The micro-ops issue has not passed, oldest first: this cycle's
    // candidates, then as many again, one of which follows each candidate that
    // issues. A stored micro-op leads to the next one in its group or the group
    // behind; group_in's follow the stored ones.
    localparam int UPCOMING = 2 * ISSUE_LIMIT;

    slot_t [UPCOMING-1:0] buffered; // the stored ones; the valid ones come first
    slot_t [UPCOMING-1:0] upcoming;
    logic [UPCOMING-1:0] stored_micro_ops; // one-hot or zero: the number of valid bits in buffered

    function automatic slot_t next_stored(
        input slot_t slot,
        input logic [BUFFER_ROWS-1:0][WIDTH-1:0] current,
        input buffer_row_t stored_end
    );
        slot_t result;
        buffer_row_t behind;

        behind = slot.row + 1'b1;
        if (!slot.lane && current[slot.row][WIDTH-1] && WIDTH > 1) begin
            result.valid = slot.valid;
            result.row = slot.row;
            result.lane = 1'b1;
        end
        else begin
            result.valid = slot.valid && behind != stored_end;
            result.row = behind;
            result.lane = !current[behind][0];
        end
        return result;
    endfunction

    always_comb begin
        slot_t [UPCOMING-1:0] arriving; // group_in's

        arriving = '0;
        arriving[0].valid = |group_in_current;
        arriving[0].row = stored_tail;
        arriving[0].lane = !group_in_current[0];
        if (WIDTH > 1) begin
            arriving[1].valid = &group_in_current;
            arriving[1].row = stored_tail;
            arriving[1].lane = 1'b1;
        end
        for (int i = 0; i < UPCOMING; i++) begin
            if (i < ISSUE_LIMIT) begin
                buffered[i] = stored_slot[issue_tag[i][0]];
            end
            else begin
                buffered[i] = next_stored(buffered[i-1], stored_current, stored_tail);
            end
        end
        for (int i = 0; i < UPCOMING; i++) begin
            stored_micro_ops[i] = !buffered[i].valid;
            for (int older = 0; older < i; older++) begin
                stored_micro_ops[i] = stored_micro_ops[i] && buffered[older].valid;
            end
        end
        for (int i = 0; i < UPCOMING; i++) begin
            upcoming[i] = '0;
            for (int stored = 0; stored <= i; stored++) begin
                if (stored_micro_ops[stored]) begin
                    upcoming[i] = arriving[i-stored];
                end
            end
            if (buffered[i].valid) begin
                upcoming[i] = buffered[i];
            end
        end
    end

    // Compact issue/scoreboard metadata registered alongside stored_slot so
    // stored_facts and stored_scoreboard_ready read directly from flip-flops
    // without traversing the wide uop_t input-buffer LUTRAMs.
    typedef struct packed {
        logic read_rs1;
        regidx_t rs1;
        logic read_rs2;
        regidx_t rs2;
        logic writes;
        regidx_t rd;
        fu_class_t fu_class;
        logic no_cost;
        logic any_unit;
        logic memory;
        logic unpredictable;
        latency_t return_lat;
        latency_t relative_lat;
    } issue_meta_t;

    function automatic issue_meta_t extract_meta(input uop_t uop);
        issue_meta_t meta;

        meta.read_rs1 = uop.read_rs1;
        meta.rs1 = uop.rs1;
        meta.read_rs2 = uop.read_rs2;
        meta.rs2 = uop.rs2;
        meta.writes = uop.write_rd && !uop.any_unit;
        meta.rd = uop.rd;
        meta.fu_class = uop.fu_class;
        meta.no_cost = uop.no_cost;
        meta.any_unit = uop.any_unit;
        meta.memory = memory_kind(uop.kind);
        meta.unpredictable = memory_kind(uop.kind) && MEM_EXTRA_ASSUMED_LAT == 0;
        meta.return_lat = uop.no_cost ? '0 : latency_t'(fu_return_lat(uop.fu_class));
        meta.relative_lat = latency_t'(fu_src_lat(uop.fu_class));
        return meta;
    endfunction

    // The candidates' micro-ops, each read once in the bank of its tag: bank
    // holds candidate 0 when the parity of tail is bank, else candidate 1. One
    // RAM per input lane keeps the stored groups; a candidate of the arriving
    // group bypasses it.
    uop_t [BANKS-1:0][WIDTH-1:0] stored_uop;
    uop_t [BANKS-1:0] bank_uop;
    uop_t [ISSUE_LIMIT-1:0] candidate; // the same micro-ops in program order
    issue_meta_t [WIDTH-1:0][ISSUE_LIMIT-1:0] stored_meta_ram; // metadata for buffered[ISSUE_LIMIT..UPCOMING-1]
    issue_meta_t [ISSUE_LIMIT-1:0] stored_meta_p; // program-order registered metadata mirroring buffered[0..ISSUE_LIMIT-1]
    logic [ISSUE_LIMIT-1:0] stored_valid_p; // program-order registered valid bits mirroring buffered[0..ISSUE_LIMIT-1]
    issue_meta_t [BANKS-1:0] bank_meta;
    issue_meta_t [ISSUE_LIMIT-1:0] candidate_meta;
    issue_meta_t [ISSUE_LIMIT-1:0] stored_candidate_meta;

    for (genvar lane_index = 0; lane_index < WIDTH; lane_index++) begin : input_lanes
        buffer_row_t [BANKS-1:0] read_row;
        uop_t [BANKS-1:0] read_uop;
        buffer_row_t [ISSUE_LIMIT-1:0] meta_read_row;
        issue_meta_t [ISSUE_LIMIT-1:0] read_meta;

        for (genvar bank = 0; bank < BANKS; bank++) begin : reads
            assign read_row[bank] = stored_slot[bank].row;
            assign stored_uop[bank][lane_index] = read_uop[bank];
        end
        for (genvar port = 0; port < ISSUE_LIMIT; port++) begin : meta_reads
            assign meta_read_row[port] = buffered[ISSUE_LIMIT + port].row;
            assign stored_meta_ram[lane_index][port] = read_meta[port];
        end

        lut_ram #(
            .WIDTH($bits(uop_t)),
            .ADDRESS_WIDTH(BUFFER_INDEX_W),
            .READ_PORTS(BANKS)
        ) stored (
            .clk(clk),
            .write_enable(group_in_present),
            .write_address(stored_tail),
            .write_data(group_in[lane_index]),
            .read_address(read_row),
            .read_data(read_uop)
        );

        lut_ram #(
            .WIDTH($bits(issue_meta_t)),
            .ADDRESS_WIDTH(BUFFER_INDEX_W),
            .READ_PORTS(ISSUE_LIMIT)
        ) stored_meta (
            .clk(clk),
            .write_enable(group_in_present),
            .write_address(stored_tail),
            .write_data(extract_meta(group_in[lane_index])),
            .read_address(meta_read_row),
            .read_data(read_meta)
        );
    end

    // Stored-only micro-ops for BUFFER >= 2 can_reserve decoupling.
    localparam bit DECOUPLED_RESERVE = BUFFER >= 2;

    issue_meta_t [WIDTH-1:0] group_in_meta;

    always_comb begin
        for (int lane_i = 0; lane_i < WIDTH; lane_i++) begin
            group_in_meta[lane_i] = extract_meta(group_in[lane_i]);
        end
        for (int bank = 0; bank < BANKS; bank++) begin
            logic arriving_lane;

            // Direct arriving lane selection without walking upcoming[0..3]:
            // candidate 0 (or candidate 1 when candidate 0 is stored) takes
            // group_in[!group_in_current[0]]; otherwise candidate 1 takes lane 1.
            arriving_lane = (WIDTH > 1) ?
                ((1'(bank) == tail[0] || stored_slot[tail[0]].valid) ? !group_in_current[0] : 1'b1) : 1'b0;
            if (stored_slot[bank].valid) begin
                bank_uop[bank] = stored_uop[bank][stored_slot[bank].lane && WIDTH > 1];
                bank_meta[bank] = stored_meta_p[ISSUE_LIMIT > 1 ? (1'(bank) ^ tail[0]) : 0];
            end
            else begin
                bank_uop[bank] = group_in[arriving_lane && WIDTH > 1];
                bank_meta[bank] = group_in_meta[arriving_lane && WIDTH > 1];
            end
        end
    end

    for (genvar j = 0; j < ISSUE_LIMIT; j++) begin : program_order
        assign candidate[j] = bank_uop[issue_tag[j][0]];
        assign stored_candidate_meta[j] = stored_meta_p[j];
    end

    // Direct program-order metadata selection for 2-wide decode/issue using
    // program-order stored_meta_p[0..1] removes tail[0] from the scoreboard
    // lookup path and shares one 4-uop register-table lookup across {s0,s1,g0,g1}.
    localparam bit DUAL_STREAM_QUERY = (ISSUE_LIMIT == 2) && (WIDTH == 2);
    localparam bit SHARED_4UOP_SB = DUAL_STREAM_QUERY && DECOUPLED_RESERVE;
    issue_meta_t [ISSUE_LIMIT-1:0] sb_lane_meta;

    if (DUAL_STREAM_QUERY) begin : direct_candidate_meta
        always_comb begin
            issue_meta_t arr0_m;

            arr0_m = group_in_current[0] ? group_in_meta[0] : group_in_meta[1];
            candidate_meta[0] = stored_valid_p[0] ? stored_meta_p[0] : arr0_m;
            candidate_meta[1] = stored_valid_p[1] ? stored_meta_p[1] :
                (stored_valid_p[0] ? arr0_m : group_in_meta[1]);
        end
    end
    else begin : banked_candidate_meta
        for (genvar j = 0; j < ISSUE_LIMIT; j++) begin : lane
            assign candidate_meta[j] = bank_meta[issue_tag[j][0]];
        end
    end

    for (genvar j = 0; j < ISSUE_LIMIT; j++) begin : sb_meta_sel
        assign sb_lane_meta[j] = SHARED_4UOP_SB ? group_in_meta[j] : candidate_meta[j];
    end

    // Scoreboard queries for the candidates; can_issue[j] assumes every
    // earlier candidate issues, which holds whenever candidate j issues.
    logic [ISSUE_LIMIT-1:0][1:0] query_read;
    (* max_fanout = 24 *) regidx_t [ISSUE_LIMIT-1:0][1:0] query_source;
    latency_t [ISSUE_LIMIT-1:0] query_relative_lat;
    logic [ISSUE_LIMIT-1:0] query_writes;
    regidx_t [ISSUE_LIMIT-1:0] query_rd;
    latency_t [ISSUE_LIMIT-1:0] query_return_lat;
    logic [ISSUE_LIMIT-1:0] query_unpredictable;
    logic [ISSUE_LIMIT-1:0] mark_writes;
    regidx_t [ISSUE_LIMIT-1:0] mark_rd;
    latency_t [ISSUE_LIMIT-1:0] mark_return_lat;
    logic [ISSUE_LIMIT-1:0] mark_unpredictable;
    logic [ISSUE_LIMIT-1:0][1:0] stored_query_read;
    (* max_fanout = 24 *) regidx_t [ISSUE_LIMIT-1:0][1:0] stored_query_source;
    latency_t [ISSUE_LIMIT-1:0] stored_query_relative_lat;
    logic [ISSUE_LIMIT-1:0] stored_query_writes;
    regidx_t [ISSUE_LIMIT-1:0] stored_query_rd;
    latency_t [ISSUE_LIMIT-1:0] stored_query_return_lat;
    logic [ISSUE_LIMIT-1:0] stored_query_unpredictable;
    logic [LANES:0][ISSUE_LIMIT-1:0] scoreboard_ready; // [n]: when lanes 0..n-1 pop
    logic [LANES:0][ISSUE_LIMIT-1:0] stored_scoreboard_ready;
    logic [ISSUE_LIMIT-1:0][1:0] source_pending;
    logic [ISSUE_LIMIT-1:0][1:0] source_live;
    logic [ISSUE_LIMIT-1:0][1:0] source_same_cycle;
    tag_t [ISSUE_LIMIT-1:0][1:0] source_writer;
    (* max_fanout = 16 *) logic [ISSUE_LIMIT-1:0] issued;

    always_comb begin
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            query_read[j][0] = sb_lane_meta[j].read_rs1;
            query_read[j][1] = sb_lane_meta[j].read_rs2;
            query_source[j][0] = sb_lane_meta[j].rs1;
            query_source[j][1] = sb_lane_meta[j].rs2;
            query_relative_lat[j] = sb_lane_meta[j].relative_lat;
            query_writes[j] = sb_lane_meta[j].writes;
            query_rd[j] = sb_lane_meta[j].rd;
            query_return_lat[j] = sb_lane_meta[j].return_lat;
            query_unpredictable[j] = sb_lane_meta[j].unpredictable;

            mark_writes[j] = candidate_meta[j].writes;
            mark_rd[j] = candidate_meta[j].rd;
            mark_return_lat[j] = candidate_meta[j].return_lat;
            mark_unpredictable[j] = candidate_meta[j].unpredictable;

            stored_query_read[j][0] = stored_candidate_meta[j].read_rs1;
            stored_query_read[j][1] = stored_candidate_meta[j].read_rs2;
            stored_query_source[j][0] = stored_candidate_meta[j].rs1;
            stored_query_source[j][1] = stored_candidate_meta[j].rs2;
            stored_query_relative_lat[j] = stored_candidate_meta[j].relative_lat;
            stored_query_writes[j] = stored_candidate_meta[j].writes;
            stored_query_rd[j] = stored_candidate_meta[j].rd;
            stored_query_return_lat[j] = stored_candidate_meta[j].return_lat;
            stored_query_unpredictable[j] = stored_candidate_meta[j].unpredictable;
        end
    end

    localparam bit UNIFORM_SRC_LAT = (INT_SRC_LAT == MUL_SRC_LAT) &&
        (INT_SRC_LAT == DIV_SRC_LAT) && (INT_SRC_LAT == MEM_SRC_LAT);
    localparam int SRC_LAT_01 = INT_SRC_LAT > MUL_SRC_LAT ? INT_SRC_LAT : MUL_SRC_LAT;
    localparam int SRC_LAT_23 = DIV_SRC_LAT > MEM_SRC_LAT ? DIV_SRC_LAT : MEM_SRC_LAT;
    localparam int MAX_SRC_LAT = SRC_LAT_01 > SRC_LAT_23 ? SRC_LAT_01 : SRC_LAT_23;

    scoreboard #(
        .CLEAR_LANES(LANES),
        .ISSUE_LANES(ISSUE_LIMIT),
        .STORED_QUERY(DECOUPLED_RESERVE),
        .UNIFORM_SRC_LAT(UNIFORM_SRC_LAT),
        .UNIFORM_LAT(INT_SRC_LAT),
        .SHARED_4UOP(SHARED_4UOP_SB),
        .MAX_REL_LAT(MAX_SRC_LAT),
        .DIRECT_POP_COUNT(1'b1)
    ) timing_scoreboard (
        .clk(clk),
        .n_rst(n_rst),
        .flush(stream_change_now),
        .head(head),
        .leaves(decision.leaves),
        .pop_count_in(pop_count_sel),
        .pop_count_no_imm(pop_count_no_imm),
        .pop_count_imm_ok(pop_count_imm_ok),
        .pop_count_imm_fault(pop_count_imm_fault),
        .imm_valid(imm_valid),
        .imm_fault(imm_fault),
        .lane_read(query_read),
        .lane_source(query_source),
        .lane_relative_lat(query_relative_lat),
        .lane_writes(query_writes),
        .lane_rd(query_rd),
        .lane_return_lat(query_return_lat),
        .lane_unpredictable(query_unpredictable),
        .lane_tag(issue_tag),
        .issued(issued),
        .can_issue(scoreboard_ready),
        .stored_lane_read(stored_query_read),
        .stored_lane_source(stored_query_source),
        .stored_lane_relative_lat(stored_query_relative_lat),
        .stored_lane_writes(stored_query_writes),
        .stored_lane_rd(stored_query_rd),
        .stored_lane_return_lat(stored_query_return_lat),
        .stored_lane_unpredictable(stored_query_unpredictable),
        .stored_can_issue(stored_scoreboard_ready),
        .source_pending(source_pending),
        .source_live(source_live),
        .source_same_cycle(source_same_cycle),
        .source_writer(source_writer),
        .s0_valid(stored_valid_p[0]),
        .s1_valid(ISSUE_LIMIT > 1 ? stored_valid_p[ISSUE_LIMIT-1] : 1'b0),
        .g0_current(group_in_current[0]),
        .mark_writes(mark_writes),
        .mark_rd(mark_rd),
        .mark_return_lat(mark_return_lat),
        .mark_unpredictable(mark_unpredictable),
        .use_mark_ports(SHARED_4UOP_SB)
    );

    // In-order issue: each candidate takes the first capable unit that no
    // earlier candidate took this cycle, that is not stalled (or is unstalled
    // by this cycle's commit) and whose issue latency has passed. Issue stops
    // after MEM_ISSUE_LIMIT accesses, after a micro-op enters the last unit of
    // the pool, at the first candidate that cannot issue, and while the
    // in-flight queue is full. A stream change disables issue whatever the
    // candidates.
    //
    // Commit reaches issue through which unit fronts leave, the in-flight
    // room and the scoreboard's answers, all known for every popped count n
    // before commit decides; issue is planned for every n and decision.issues
    // selects the plan, or none when the cycle changes stream.
    //
    // Issue also walks the buffered groups as gem5's issue loop does. Bubbles
    // and wrong-stream micro-ops are consumed without an issue slot; the walk
    // ends at a candidate that does not issue (leaving it), behind the last
    // group, or after a candidate that ends issue. A group leaves when its last
    // slot is consumed. Disabled issue consumes nothing.
    typedef struct packed {
        logic exists;
        logic bank; // of its tag
        logic no_cost;
        logic untimed; // issues whatever the scoreboard answers
        logic memory; // a load or store
        logic [FU_COUNT-1:0] capable; // the units it may enter when they are free
    } issue_facts_t;

    // What the units and the in-flight room allow each candidate once issue
    // reaches it.
    typedef struct packed {
        logic [ISSUE_LIMIT-1:0] passes; // it issues if the scoreboard agrees
        logic [ISSUE_LIMIT-1:0] stops; // issue ends after it
        logic [ISSUE_LIMIT-1:0][FU_COUNT-1:0] takes; // one-hot or zero: the unit it enters
    } issue_picks_t;

    // Issue ends in one place: one ends_at or ends_after bit is high.
    typedef struct packed {
        logic [ISSUE_LIMIT-1:0] issues; // candidate j issues
        logic [ISSUE_LIMIT-1:0] ends_at; // at candidate j, which does not issue
        logic [ISSUE_LIMIT-1:0] ends_after; // after candidate j, which issues
        logic [BANKS-1:0][FU_COUNT-1:0] enters; // one-hot or zero: the unit the bank's candidate enters
    } issue_plan_t;

    localparam bit FAST_STORED_RESERVE = DECOUPLED_RESERVE && (ISSUE_LIMIT == 2) &&
        (INT_UNITS == 2) && (MUL_UNIT_COUNT == 1) && (FU_MEM_INDEX - FU_FIRST_DIV == 1);
    localparam bit FAST_UNIT_MAP = (ISSUE_LIMIT == 2) && (INT_UNITS == 2) &&
        (MUL_UNIT_COUNT == 1) && (FU_MEM_INDEX - FU_FIRST_DIV == 1);
    logic issue_enabled_normal; // issue_enabled without interrupt_take (severed from memory_idle)
    logic issue_enabled; // whatever commit does
    issue_facts_t [ISSUE_LIMIT-1:0] facts;
    issue_facts_t [ISSUE_LIMIT-1:0] stored_facts;
    issue_picks_t [LANES:0] picks_mem0;
    issue_picks_t [LANES:0] picks_mem1;
    issue_plan_t [LANES:0] plan_mem0;
    issue_plan_t [LANES:0] plan_mem1;
    issue_plan_t [LANES:0] stored_plan_after_mem0;
    issue_plan_t [LANES:0] stored_plan_after_mem1;
    logic [LANES:0][ISSUE_LIMIT-1:0] fast_stored_issues_mem0;
    logic [LANES:0][ISSUE_LIMIT-1:0] fast_stored_issues_mem1;
    logic [LANES:0] fast_stored_ends_after0_mem0;
    logic [LANES:0] fast_stored_ends_after0_mem1;
    issue_plan_t plan; // all zero in a cycle that changes stream

    assign issue_enabled_normal = !(wake_take || flush_pending || halted);
    assign issue_enabled = issue_enabled_normal && !interrupt_take;

    // Precompute per-uop capable masks for {s0, s1, g0, g1} before stream_reg
    // (g0_current) selection so facts.capable adds only one mux after stream_reg.
    logic [3:0][FU_COUNT-1:0] uop_capable;

    always_comb begin
        issue_meta_t [3:0] raw_meta;
        logic [FU_COUNT-1:0] arr0_cap;

        raw_meta[0] = stored_meta_p[0];
        raw_meta[1] = stored_meta_p[ISSUE_LIMIT > 1 ? 1 : 0];
        raw_meta[2] = group_in_meta[0];
        raw_meta[3] = group_in_meta[WIDTH > 1 ? 1 : 0];
        for (int u = 0; u < 4; u++) begin
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                uop_capable[u][unit] = (raw_meta[u].any_unit ||
                    fu_class_of(unit) == raw_meta[u].fu_class) && unit_insert_ready[unit];
            end
        end
        arr0_cap = group_in_current[0] ? uop_capable[2] : uop_capable[3];

        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            if (ISSUE_LIMIT == 2 && WIDTH == 2) begin
                if (j == 0) begin
                    facts[j].exists = stored_valid_p[0] || (|group_in_current);
                end
                else begin
                    facts[j].exists = stored_valid_p[1] ||
                        (stored_valid_p[0] ? (|group_in_current) : (&group_in_current));
                end
            end
            else begin
                facts[j].exists = upcoming[j].valid;
            end
            facts[j].bank = issue_tag[j][0];
            facts[j].no_cost = candidate_meta[j].no_cost;
            facts[j].untimed = candidate_meta[j].no_cost || candidate_meta[j].any_unit;
            facts[j].memory = candidate_meta[j].memory;
            stored_facts[j].exists = stored_valid_p[j];
            stored_facts[j].bank = issue_tag[j][0];
            stored_facts[j].no_cost = stored_candidate_meta[j].no_cost;
            stored_facts[j].untimed = stored_candidate_meta[j].no_cost || stored_candidate_meta[j].any_unit;
            stored_facts[j].memory = stored_candidate_meta[j].memory;
            if (DUAL_STREAM_QUERY) begin
                stored_facts[j].capable = uop_capable[j];
                if (j == 0) begin
                    facts[j].capable = stored_valid_p[0] ? uop_capable[0] : arr0_cap;
                end
                else begin
                    facts[j].capable = stored_valid_p[1] ? uop_capable[1] :
                        (stored_valid_p[0] ? arr0_cap : uop_capable[3]);
                end
            end
            else begin
                for (int unit = 0; unit < FU_COUNT; unit++) begin
                    facts[j].capable[unit] = (candidate_meta[j].any_unit ||
                        fu_class_of(unit) == candidate_meta[j].fu_class) && unit_insert_ready[unit];
                    stored_facts[j].capable[unit] = (stored_candidate_meta[j].any_unit ||
                        fu_class_of(unit) == stored_candidate_meta[j].fu_class) && unit_insert_ready[unit];
                end
            end
        end
    end

    // One-hot lowest set bit without a carry chain (1 LUT6 per bit for FU_COUNT <= 6).
    function automatic logic [FU_COUNT-1:0] first_unit_onehot(input logic [FU_COUNT-1:0] mask);
        logic [FU_COUNT-1:0] res;

        for (int u = 0; u < FU_COUNT; u++) begin
            if (u == 0) begin
                res[u] = mask[0];
            end
            else begin
                res[u] = mask[u] && (mask & ((FU_COUNT'(1) << u) - FU_COUNT'(1))) == '0;
            end
        end
        return res;
    endfunction

    // The first unit is picked as a one-hot priority over the open units, so
    // the search costs a few gates per candidate. What earlier candidates take
    // counts whether or not they issue: a candidate issues only behind those
    // that do.
    function automatic issue_picks_t pick_units(
        input logic enabled,
        input logic [FU_COUNT-1:0] free, // the unit's front is empty or leaves this cycle
        input logic [ISSUE_LIMIT-1:0] fits, // candidate j still fits in the in-flight queue
        input issue_facts_t [ISSUE_LIMIT-1:0] candidates
    );
        issue_picks_t result;
        logic [FU_COUNT-1:0] taken;
        logic [ISSUE_COUNT_W-1:0] memory_issued;

        result = '0;
        if (FAST_UNIT_MAP) begin
            localparam int LAST_J = ISSUE_LIMIT - 1;
            logic [FU_COUNT-1:0] o0;
            logic [FU_COUNT-1:0] t0;
            logic [FU_COUNT-1:0] o1;
            logic [FU_COUNT-1:0] t1;

            o0 = candidates[0].capable & free;
            t0 = candidates[0].no_cost ? '0 : first_unit_onehot(o0);
            result.takes[0] = t0;
            result.passes[0] = enabled && candidates[0].exists && fits[0] && (candidates[0].no_cost || (|o0));
            result.stops[0] = (MEM_ISSUE_LIMIT == 1 && candidates[0].memory) || t0[FU_COUNT-1];

            o1 = candidates[LAST_J].capable & free & ~t0;
            t1 = candidates[LAST_J].no_cost ? '0 : first_unit_onehot(o1);
            result.takes[LAST_J] = t1;
            result.passes[LAST_J] = enabled && candidates[LAST_J].exists && fits[LAST_J] &&
                (candidates[LAST_J].no_cost || (|o1));
            result.stops[LAST_J] = 1'b1;
            return result;
        end
        taken = '0;
        memory_issued = '0;
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            logic [FU_COUNT-1:0] open; // units candidate j may take

            open = candidates[j].capable & free & ~taken;
            result.takes[j] = candidates[j].no_cost ? '0 : first_unit_onehot(open);
            result.passes[j] = (enabled && candidates[j].exists && fits[j]) && (candidates[j].no_cost || (|open));
            taken = taken | result.takes[j];
            if (candidates[j].memory) begin
                memory_issued = memory_issued + 1'b1;
            end
            result.stops[j] = j + 1 == ISSUE_LIMIT || memory_issued == ISSUE_COUNT_W'(MEM_ISSUE_LIMIT) ||
                result.takes[j][FU_COUNT-1];
        end
        return result;
    endfunction

    function automatic issue_plan_t plan_issue(
        input issue_picks_t picks,
        input logic [ISSUE_LIMIT-1:0] ready, // the scoreboard lets candidate j issue
        input issue_facts_t [ISSUE_LIMIT-1:0] candidates
    );
        issue_plan_t result;
        logic [ISSUE_LIMIT-1:0] able; // candidate j issues if issue reaches it

        result = '0;
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            able[j] = picks.passes[j] && (candidates[j].untimed || ready[j]);
        end
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            logic [ISSUE_LIMIT-1:0] passed; // issue goes on past the earlier candidates; high elsewhere

            for (int earlier = 0; earlier < ISSUE_LIMIT; earlier++) begin
                passed[earlier] = earlier >= j || (able[earlier] && !picks.stops[earlier]);
            end
            result.issues[j] = (&passed) && able[j];
            result.ends_at[j] = (&passed) && !able[j];
            result.ends_after[j] = (&passed) && (able[j] && picks.stops[j]);
        end
        for (int bank = 0; bank < BANKS; bank++) begin
            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                if (candidates[j].bank == 1'(bank)) begin
                    result.enters[bank] = {FU_COUNT{result.issues[j]}} & picks.takes[j];
                end
            end
        end
        return result;
    endfunction

    // Fast stored-candidate issue predicate for the standard 2-wide pool
    // (INT0, INT1, MUL, DIV, MEM, MISC): avoids two full 6-unit priority
    // encoders on the can_reserve path while matching pick_units + plan_issue.
    function automatic logic [2:0] fast_stored_pair(
        input logic enabled,
        input logic [FU_COUNT-1:0] free,
        input logic [ISSUE_LIMIT-1:0] fits,
        input logic [ISSUE_LIMIT-1:0] ready,
        input issue_facts_t [ISSUE_LIMIT-1:0] cands
    );
        localparam int LAST_J = ISSUE_LIMIT - 1;
        logic [FU_COUNT-1:0] o0;
        logic [FU_COUNT-1:0] o1;
        logic [FU_COUNT-1:0] t0;
        logic c0_passes;
        logic c0_able;
        logic c0_stops;
        logic c1_has_unit;
        logic c1_able;

        o0 = cands[0].capable & free;
        o1 = cands[LAST_J].capable & free;
        t0 = cands[0].no_cost ? '0 : first_unit_onehot(o0);
        c0_passes = enabled && cands[0].exists && fits[0] && (cands[0].no_cost || (|o0));
        c0_able = c0_passes && (cands[0].untimed || ready[0]);
        c0_stops = (MEM_ISSUE_LIMIT == 1 && cands[0].memory) || t0[FU_COUNT-1];
        c1_has_unit = cands[LAST_J].no_cost || (|(o1 & ~t0));
        c1_able = c0_able && !c0_stops && enabled && cands[LAST_J].exists && fits[LAST_J] && c1_has_unit &&
            (cands[LAST_J].untimed || ready[LAST_J]);
        // Return {ends_after0, issues[1], issues[0]}.
        return {c0_able && c0_stops, c1_able, c0_able};
    endfunction

    // One pick_units per popped count n using free_eff; for can_reserve,
    // both early_enable cases are evaluated from issue_enabled_normal so
    // memory_request_ready and memory_idle enter only at the final select.
    always_comb begin
        for (int n = 0; n <= LANES; n++) begin
            logic [FU_COUNT-1:0] free;
            logic [FU_COUNT-1:0] free_mem1;
            issue_picks_t stored_stays;
            issue_picks_t stored_leaves;
            logic [2:0] pair_mem0;
            logic [2:0] pair_mem1;

            for (int unit = 0; unit < FU_COUNT; unit++) begin
                free[unit] = !unit_stalled[unit] || complete_after[n][unit];
            end
            free_mem1 = free;
            free_mem1[FU_MEM_INDEX] = 1'b1;
            picks_mem0[n] = pick_units(issue_enabled_normal, free, room_after[n], facts);
            picks_mem1[n] = pick_units(issue_enabled_normal, free_mem1, room_after[n], facts);
            plan_mem0[n] = plan_issue(picks_mem0[n], scoreboard_ready[n], facts);
            plan_mem1[n] = plan_issue(picks_mem1[n], scoreboard_ready[n], facts);
            if (FAST_STORED_RESERVE) begin
                pair_mem0 = fast_stored_pair(issue_enabled_normal, free, room_after[n],
                    stored_scoreboard_ready[n], stored_facts);
                pair_mem1 = fast_stored_pair(issue_enabled_normal, free_mem1, room_after[n],
                    stored_scoreboard_ready[n], stored_facts);
                fast_stored_issues_mem0[n] = pair_mem0[1:0];
                fast_stored_ends_after0_mem0[n] = pair_mem0[2];
                fast_stored_issues_mem1[n] = pair_mem1[1:0];
                fast_stored_ends_after0_mem1[n] = pair_mem1[2];
                stored_plan_after_mem0[n] = '0;
                stored_plan_after_mem1[n] = '0;
            end
            else begin
                fast_stored_issues_mem0[n] = '0;
                fast_stored_ends_after0_mem0[n] = 1'b0;
                fast_stored_issues_mem1[n] = '0;
                fast_stored_ends_after0_mem1[n] = 1'b0;
                if (DECOUPLED_RESERVE) begin
                    stored_stays = pick_units(issue_enabled_normal, free, room_after[n], stored_facts);
                    stored_leaves = pick_units(issue_enabled_normal, free_mem1, room_after[n], stored_facts);
                    stored_plan_after_mem0[n] = plan_issue(stored_stays, stored_scoreboard_ready[n], stored_facts);
                    stored_plan_after_mem1[n] = plan_issue(stored_leaves, stored_scoreboard_ready[n], stored_facts);
                end
                else begin
                    stored_plan_after_mem0[n] = '0;
                    stored_plan_after_mem1[n] = '0;
                end
            end
        end
    end

    // Fold resp_valid, early_enable, interrupt_take and interrupt_wait into
    // three effective (no_imm, imm_ok, imm_fault) issue masks split by whether
    // the memory unit frees early (m0 vs m1). This replaces seven redundant
    // 7-wide dot products + post-mux layers across issued, next_stored_head,
    // can_reserve, unit_push and datapath_push with three direct 3-LUT products.
    logic [2:0][LANES:0] eff_issues_m0;
    logic [2:0][LANES:0] eff_issues_m1;
    (* keep = "true" *) logic [2:0][ISSUE_LIMIT-1:0] issued_imm_choices; // 0=no_imm, 1=imm_ok, 2=imm_fault
    logic [2:0][ISSUE_LIMIT-1:0] ends_at_imm;
    logic [2:0][ISSUE_LIMIT-1:0] ends_after_imm;
    logic [2:0][FU_COUNT-1:0] enter0_imm;
    logic [2:0][FU_COUNT-1:0] enter1_imm;
    logic use_req_plan;

    assign use_req_plan = imm_valid || early_enable;

    function automatic logic dot_m01(
        input logic [LANES:0] mask0,
        input logic [LANES:0] mask1,
        input logic [LANES:0] val0,
        input logic [LANES:0] val1
    );
        logic [LANES:0] terms;

        for (int n = 0; n <= LANES; n++) begin
            terms[n] = (mask0[n] && val0[n]) || (mask1[n] && val1[n]);
        end
        return |terms;
    endfunction

    always_comb begin
        logic [2:0][LANES:0] eff_issues_c;
        logic [2:0][LANES:0] eff_mem_free_c;
        logic [LANES:0] resp_only_issues;

        resp_only_issues = resp_valid ? decision_resp_only_r1.issues : {{LANES{1'b0}}, 1'b1};
        eff_issues_c[0] = interrupt_take ? '0 :
            (interrupt_wait ? resp_only_issues :
                (resp_valid ? decision_choices_full[OUTCOME_NONE_RESP].issues :
                    decision_choices_full[OUTCOME_NONE_NO_RESP].issues));
        eff_issues_c[1] = interrupt_take ? '0 :
            (interrupt_wait ? resp_only_issues : decision_choices_full[OUTCOME_ACCEPTED].issues);
        eff_issues_c[2] = interrupt_take ? '0 :
            (interrupt_wait ? resp_only_issues : decision_choices_full[OUTCOME_FAULTED].issues);

        eff_mem_free_c[0] = early_enable ?
            (resp_valid ? early_after_no_ready_r1 : early_after_no_ready_r0) : '0;
        eff_mem_free_c[1] = (!interrupt_take && !interrupt_wait) ? early_after_no_ready_r0 : '0;
        eff_mem_free_c[2] = (!interrupt_take && !interrupt_wait) ? early_after_no_ready_r0 : '0;

        for (int c = 0; c < 3; c++) begin
            eff_issues_m0[c] = eff_issues_c[c] & ~eff_mem_free_c[c];
            eff_issues_m1[c] = eff_issues_c[c] & eff_mem_free_c[c];
        end

        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            logic [LANES:0] iss_m0;
            logic [LANES:0] iss_m1;
            logic [LANES:0] ea_m0;
            logic [LANES:0] ea_m1;
            logic [LANES:0] ef_m0;
            logic [LANES:0] ef_m1;

            for (int n = 0; n <= LANES; n++) begin
                iss_m0[n] = plan_mem0[n].issues[j];
                iss_m1[n] = plan_mem1[n].issues[j];
                ea_m0[n] = plan_mem0[n].ends_at[j];
                ea_m1[n] = plan_mem1[n].ends_at[j];
                ef_m0[n] = plan_mem0[n].ends_after[j];
                ef_m1[n] = plan_mem1[n].ends_after[j];
            end
            for (int c = 0; c < 3; c++) begin
                issued_imm_choices[c][j] = dot_m01(eff_issues_m0[c], eff_issues_m1[c], iss_m0, iss_m1);
                ends_at_imm[c][j] = dot_m01(eff_issues_m0[c], eff_issues_m1[c], ea_m0, ea_m1);
                ends_after_imm[c][j] = dot_m01(eff_issues_m0[c], eff_issues_m1[c], ef_m0, ef_m1);
            end
        end
        for (int unit = 0; unit < FU_COUNT; unit++) begin
            logic [LANES:0] e0_m0;
            logic [LANES:0] e0_m1;
            logic [LANES:0] e1_m0;
            logic [LANES:0] e1_m1;

            for (int n = 0; n <= LANES; n++) begin
                e0_m0[n] = plan_mem0[n].enters[0][unit];
                e0_m1[n] = plan_mem1[n].enters[0][unit];
                e1_m0[n] = plan_mem0[n].enters[1][unit];
                e1_m1[n] = plan_mem1[n].enters[1][unit];
            end
            for (int c = 0; c < 3; c++) begin
                enter0_imm[c][unit] = dot_m01(eff_issues_m0[c], eff_issues_m1[c], e0_m0, e0_m1);
                enter1_imm[c][unit] = FAST_UNIT_MAP ? 1'b0 :
                    dot_m01(eff_issues_m0[c], eff_issues_m1[c], e1_m0, e1_m1);
            end
        end
        plan = '0;
        plan.enters[0] = imm_valid ? (imm_fault ? enter0_imm[2] : enter0_imm[1]) : enter0_imm[0];
        plan.enters[1] = imm_valid ? (imm_fault ? enter1_imm[2] : enter1_imm[1]) : enter1_imm[0];
    end

    // Where issue ends decides the input buffer's next head and can_reserve.
    // Folding resp_valid, early_enable, interrupt_take and interrupt_wait into
    // three effective issue masks puts late (imm_valid, imm_fault) on one LUT5.
    (* keep = "true" *) buffer_row_t [2:0] next_stored_head_imm_choices;
    (* keep = "true" *) logic [2:0] can_reserve_imm_choices;
    buffer_row_t next_stored_head; // meaningful unless the cycle changes stream

    always_comb begin
        buffer_row_t [ISSUE_LIMIT-1:0] head_at; // next_stored_head when issue ends at candidate j
        buffer_row_t [ISSUE_LIMIT-1:0] head_after; // when it ends after candidate j
        logic [ISSUE_LIMIT-1:0] leaves_at; // a group has left by then
        logic [ISSUE_LIMIT-1:0] leaves_after;
        slot_t s0;
        logic s0_at_head;
        logic head_has_two;
        logic base_reserve;
        logic [LANES:0] gl_m0;
        logic [LANES:0] gl_m1;
        logic [2:0] cr_always;
        logic [2:0][LANES:0] cr_m0;
        logic [2:0][LANES:0] cr_m1;

        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            head_at[j] = upcoming[j].valid ? upcoming[j].row : tail_after;
            head_after[j] = upcoming[j].row + buffer_row_t'(upcoming[j].lane == 1'(WIDTH - 1));
        end
        if (!issue_enabled_normal) begin
            head_at[0] = stored_head;
        end
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            leaves_at[j] = head_at[j] != stored_head;
            leaves_after[j] = head_after[j] != stored_head;
        end
        s0 = stored_slot[tail[0]];
        s0_at_head = s0.valid && s0.row == stored_head;
        head_has_two = (WIDTH > 1) && s0_at_head && !s0.lane && stored_current[stored_head][1];
        for (int n = 0; n <= LANES; n++) begin
            if (FAST_STORED_RESERVE) begin
                if (!issue_enabled_normal) begin
                    gl_m0[n] = 1'b0;
                    gl_m1[n] = 1'b0;
                end
                else if (!s0_at_head) begin
                    gl_m0[n] = 1'b1;
                    gl_m1[n] = 1'b1;
                end
                else if (head_has_two) begin
                    gl_m0[n] = fast_stored_issues_mem0[n][ISSUE_LIMIT - 1];
                    gl_m1[n] = fast_stored_issues_mem1[n][ISSUE_LIMIT - 1];
                end
                else if (WIDTH == 1 || s0.lane == 1'(WIDTH - 1)) begin
                    gl_m0[n] = fast_stored_issues_mem0[n][0];
                    gl_m1[n] = fast_stored_issues_mem1[n][0];
                end
                else begin
                    gl_m0[n] = fast_stored_issues_mem0[n][0] && !fast_stored_ends_after0_mem0[n];
                    gl_m1[n] = fast_stored_issues_mem1[n][0] && !fast_stored_ends_after0_mem1[n];
                end
            end
            else if (DECOUPLED_RESERVE) begin
                if (!issue_enabled_normal) begin
                    gl_m0[n] = 1'b0;
                    gl_m1[n] = 1'b0;
                end
                else if (!s0_at_head) begin
                    gl_m0[n] = 1'b1;
                    gl_m1[n] = 1'b1;
                end
                else if (head_has_two) begin
                    gl_m0[n] = (ISSUE_LIMIT > 1) && stored_plan_after_mem0[n].issues[ISSUE_LIMIT - 1];
                    gl_m1[n] = (ISSUE_LIMIT > 1) && stored_plan_after_mem1[n].issues[ISSUE_LIMIT - 1];
                end
                else if (WIDTH == 1 || s0.lane == 1'(WIDTH - 1)) begin
                    gl_m0[n] = stored_plan_after_mem0[n].issues[0];
                    gl_m1[n] = stored_plan_after_mem1[n].issues[0];
                end
                else begin
                    gl_m0[n] = stored_plan_after_mem0[n].issues[0] && !stored_plan_after_mem0[n].ends_after[0];
                    gl_m1[n] = stored_plan_after_mem1[n].issues[0] && !stored_plan_after_mem1[n].ends_after[0];
                end
            end
            else begin
                gl_m0[n] = |{plan_mem0[n].ends_at & leaves_at, plan_mem0[n].ends_after & leaves_after};
                gl_m1[n] = |{plan_mem1[n].ends_at & leaves_at, plan_mem1[n].ends_after & leaves_after};
            end
        end

        base_reserve = flush_pending || halted || !buffer_full;
        begin : build_cr_masks
            logic chg_resp;
            logic chg_no_imm;
            logic chg_imm_ok;
            logic chg_imm_fault;
            logic [LANES:0] wait_m0;

            chg_resp = resp_valid && |(decision_resp_only_r1.popped & changed_resp_only_r1);
            chg_no_imm = resp_valid ?
                |(decision_choices_full[OUTCOME_NONE_RESP].popped & changed_by_outcome[OUTCOME_NONE_RESP]) :
                |(decision_choices_full[OUTCOME_NONE_NO_RESP].popped & changed_by_outcome[OUTCOME_NONE_NO_RESP]);
            chg_imm_ok = |(decision_choices_full[OUTCOME_ACCEPTED].popped & changed_by_outcome[OUTCOME_ACCEPTED]);
            chg_imm_fault = |(decision_choices_full[OUTCOME_FAULTED].popped & changed_by_outcome[OUTCOME_FAULTED]);
            wait_m0 = resp_valid ? decision_resp_only_r1.issues : {{LANES{1'b0}}, 1'b1};

            cr_always[0] = base_reserve || (!interrupt_take && (interrupt_wait ? chg_resp : chg_no_imm));
            cr_always[1] = base_reserve || (!interrupt_take && (interrupt_wait ? chg_resp : chg_imm_ok));
            cr_always[2] = base_reserve || (!interrupt_take && (interrupt_wait ? chg_resp : chg_imm_fault));
            for (int c = 0; c < 3; c++) begin
                cr_m0[c] = interrupt_take ? '0 : (interrupt_wait ? wait_m0 : eff_issues_m0[c]);
                cr_m1[c] = (interrupt_take || interrupt_wait) ? '0 : eff_issues_m1[c];
                can_reserve_imm_choices[c] = cr_always[c] || dot_m01(cr_m0[c], cr_m1[c], gl_m0, gl_m1);
            end
        end
        can_reserve = imm_valid ?
            (imm_fault ? can_reserve_imm_choices[2] : can_reserve_imm_choices[1]) :
            can_reserve_imm_choices[0];

        for (int c = 0; c < 3; c++) begin
            for (int index = 0; index < BUFFER_INDEX_W; index++) begin
                logic [ISSUE_LIMIT-1:0] bits_at;
                logic [ISSUE_LIMIT-1:0] bits_after;

                for (int j = 0; j < ISSUE_LIMIT; j++) begin
                    bits_at[j] = head_at[j][index];
                    bits_after[j] = head_after[j][index];
                end
                next_stored_head_imm_choices[c][index] = interrupt_take ? stored_head[index] :
                    (|{ends_at_imm[c] & bits_at, ends_after_imm[c] & bits_after});
            end
        end
        next_stored_head = imm_valid ?
            (imm_fault ? next_stored_head_imm_choices[2] : next_stored_head_imm_choices[1]) :
            next_stored_head_imm_choices[0];
    end

    assign issued = imm_valid ?
        (imm_fault ? issued_imm_choices[2] : issued_imm_choices[1]) :
        issued_imm_choices[0];

    logic [ISSUE_LIMIT:0] issue_count; // one-hot: the number of candidates that issue

    always_comb begin
        for (int taken = 0; taken <= ISSUE_LIMIT; taken++) begin
            issue_count[taken] = (taken == 0 || issued[(taken + ISSUE_LIMIT - 1) % ISSUE_LIMIT]) &&
                (taken == ISSUE_LIMIT || !issued[taken % ISSUE_LIMIT]);
        end
    end

    // The same decisions in the candidates' banks.
    tag_t [BANKS-1:0] bank_tag;
    logic [BANKS-1:0] bank_issued;

    always_comb begin
        for (int bank = 0; bank < BANKS; bank++) begin
            issue_row[bank] = first_row(tail, bank);
            bank_tag[bank] = {issue_row[bank], 1'(bank)};
            bank_issued[bank] = 1'b0;
            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                if (issue_tag[j][0] == 1'(bank)) begin
                    bank_issued[bank] = issued[j];
                end
            end
            issue_unit[bank] = '0;
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                if (plan.enters[bank][unit]) begin
                    issue_unit[bank] = issue_unit[bank] | fu_index_t'(unit);
                end
            end
        end
    end

    // Operands at issue: register file, result RAM or a result bus this cycle;
    // otherwise the writer to wait for. Writer state is from the start of the
    // cycle, so a writer committing now is still read from its result RAM. The
    // value is selected by where it would come from; ready alone tells whether
    // it is there. An operand that is not read either names x0 or goes unused,
    // so the register file supplies its zero.
    operand_t [BANKS-1:0][1:0] bank_operands;
    logic [BANKS-1:0][1:0] operand_live;
    logic [BANKS-1:0][1:0] operand_same_cycle;

    always_comb begin
        for (int bank = 0; bank < BANKS; bank++) begin
            registers_if.read_address[2 * bank] = bank_uop[bank].rs1;
            registers_if.read_address[2 * bank + 1] = bank_uop[bank].rs2;
            operand_live[bank] = '0;
            operand_same_cycle[bank] = '0;
            operand_writer[bank] = '0;
            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                if (issue_tag[j][0] == 1'(bank)) begin
                    operand_live[bank] = source_live[j];
                    operand_same_cycle[bank] = source_same_cycle[j];
                    operand_writer[bank] = source_writer[j];
                end
            end
        end
        registers_if.read_address[SYSTEM_READ_PORT] = system_entry.rs1;
    end

    // Units entered by candidates 0 and 1 when they write a register (never
    // any_unit), computed directly from fu_class and int0_free so same-cycle
    // operand routing and reg_writer_unit bypass scoreboard and issue planning.
    // Evaluated on decision_choices_full so memory_idle enters only at the end.
    logic cand0_takes_int0;
    (* keep = "true" *) logic [2:0] int0_free_imm_choices; // 0=no_imm, 1=imm_ok, 2=imm_fault
    logic int0_free;
    logic [FU_COUNT-1:0] unit_free_now;
    fu_index_t cand0_unit;
    fu_index_t cand1_unit;

    // MRET and a faulting C.ADDI4SPN occupy an integer pipeline for timing
    // even though they leave its ALU idle. Route a paired ALU op past it.
    assign cand0_takes_int0 = !bank_uop[tail[0]].no_cost &&
        (bank_uop[tail[0]].fu_class == FU_INT || bank_uop[tail[0]].any_unit);

    always_comb begin
        logic [OUTCOMES-1:0] int0_free_full;
        logic int0_free_resp;
        logic int0_free_base;

        for (int o = 0; o < OUTCOMES; o++) begin
            int0_free_full[o] = unit_insert_ready[0] &&
                (!unit_stalled[0] || |(decision_choices_full[o].leaves & front_lane[0]));
        end
        int0_free_resp = unit_insert_ready[0] &&
            (!unit_stalled[0] || |(decision_resp_only.leaves & front_lane[0]));
        int0_free_base = unit_insert_ready[0] && !unit_stalled[0];
        int0_free_imm_choices[0] = interrupt_take ? int0_free_base :
            (interrupt_wait ? int0_free_resp :
                (resp_valid ? int0_free_full[OUTCOME_NONE_RESP] : int0_free_full[OUTCOME_NONE_NO_RESP]));
        int0_free_imm_choices[1] = interrupt_take ? int0_free_base :
            (interrupt_wait ? int0_free_resp : int0_free_full[OUTCOME_ACCEPTED]);
        int0_free_imm_choices[2] = interrupt_take ? int0_free_base :
            (interrupt_wait ? int0_free_resp : int0_free_full[OUTCOME_FAULTED]);
        int0_free = imm_valid ?
            (imm_fault ? int0_free_imm_choices[2] : int0_free_imm_choices[1]) :
            int0_free_imm_choices[0];
        for (int unit = 0; unit < FU_COUNT; unit++) begin
            if (unit == 0) begin
                unit_free_now[unit] = int0_free;
            end
            else begin
                unit_free_now[unit] = unit_insert_ready[unit] &&
                    (!unit_stalled[unit] || |(decision.leaves & front_lane[unit]));
            end
        end
        cand0_unit = '0;
        if (!bank_uop[tail[0]].no_cost) begin
            case (bank_uop[tail[0]].fu_class)
                FU_INT: begin
                    cand0_unit = fu_index_t'(INT_UNITS - 1);
                    for (int unit = INT_UNITS - 1; unit >= 0; unit--) begin
                        if (unit == INT_UNITS - 1 || unit_free_now[unit]) begin
                            cand0_unit = fu_index_t'(unit);
                        end
                    end
                end

                FU_MUL: begin
                    if (MUL_UNIT_COUNT > 0) begin
                        cand0_unit = fu_index_t'(FU_FIRST_DIV - 1);
                        for (int unit = FU_FIRST_DIV - 1; unit >= FU_FIRST_MUL; unit--) begin
                            if (unit == FU_FIRST_DIV - 1 || unit_free_now[unit]) begin
                                cand0_unit = fu_index_t'(unit);
                            end
                        end
                    end
                end

                FU_DIV: begin
                    if (FU_MEM_INDEX > FU_FIRST_DIV) begin
                        cand0_unit = fu_index_t'(FU_MEM_INDEX - 1);
                        for (int unit = FU_MEM_INDEX - 1; unit >= FU_FIRST_DIV; unit--) begin
                            if (unit == FU_MEM_INDEX - 1 || unit_free_now[unit]) begin
                                cand0_unit = fu_index_t'(unit);
                            end
                        end
                    end
                end

                FU_MEM: begin
                    cand0_unit = fu_index_t'(FU_MEM_INDEX);
                end

                default: begin
                    cand0_unit = fu_index_t'(FU_MISC_INDEX);
                end
            endcase
        end
        cand1_unit = '0;
        if (FAST_UNIT_MAP && !bank_uop[!tail[0]].no_cost) begin
            case (bank_uop[!tail[0]].fu_class)
                FU_INT: begin
                    cand1_unit = (!cand0_takes_int0 && int0_free) ? fu_index_t'(0) : fu_index_t'(1);
                end

                FU_MUL: begin
                    cand1_unit = fu_index_t'(FU_FIRST_MUL);
                end

                FU_DIV: begin
                    cand1_unit = fu_index_t'(FU_FIRST_DIV);
                end

                FU_MEM: begin
                    cand1_unit = fu_index_t'(FU_MEM_INDEX);
                end

                default: begin
                    cand1_unit = fu_index_t'(FU_MISC_INDEX);
                end
            endcase
        end
    end

    always_comb begin
        for (int bank = 0; bank < BANKS; bank++) begin
            for (int source = 0; source < 2; source++) begin
                logic reads;
                tag_t writer;
                fu_index_t writer_unit; // of a writer issued in an earlier cycle
                word_t [FU_CODES-1:0] computed; // the writer's stored result if the unit computes it
                logic done;

                reads = source == 0 ? bank_uop[bank].read_rs1 : bank_uop[bank].read_rs2;
                writer = operand_writer[bank][source];
                writer_unit = reg_writer_unit[source == 0 ? bank_uop[bank].rs1 : bank_uop[bank].rs2];
                done = entry_done[writer];
                for (int code = 0; code < FU_CODES; code++) begin
                    if (code < BUS_COUNT) begin
                        computed[code] = result_read[bank][source][code];
                    end
                    else begin
                        computed[code] = computed[BUS_COUNT - 1];
                    end
                end
                bank_operands[bank][source].tag = writer;
                // An earlier candidate of this cycle has no result yet, and what
                // its tag reads of the per-entry state is not its own.
                if (operand_same_cycle[bank][source]) begin
                    bank_operands[bank][source].unit = cand0_unit;
                end
                else begin
                    bank_operands[bank][source].unit = writer_unit;
                end
                // A writer delivering on a bus this cycle is not yet in
                // entry_done; the operand enters the queue waiting and takes
                // that value from bus_r in the next cycle.
                bank_operands[bank][source].ready = !reads || !operand_live[bank][source] ||
                    (!operand_same_cycle[bank][source] && done);
                if (operand_live[bank][source]) begin
                    bank_operands[bank][source].value = computed[writer_unit];
                end
                else begin
                    bank_operands[bank][source].value = registers_if.read_data[2 * bank + source];
                end
            end
        end
    end

    // In-order issue assigns candidate 0 (tail[0]) to the first capable unit
    // before candidate 1 (!tail[0]). For int0, int1, mul, div and mem, the bank
    // that can enter the unit therefore follows directly from bank_uop[tail[0]],
    // tail[0] and int0_free without waiting for scoreboard or the issue plan.
    logic access_bank;
    logic int0_bank;
    logic int1_bank;
    logic mul_bank;
    logic div_bank;

    assign access_bank = ISSUE_LIMIT > 1 ?
        (tail[0] ^ !(memory_kind(bank_uop[tail[0]].kind) && !bank_uop[tail[0]].no_cost)) : tail[0];
    assign int0_bank = ISSUE_LIMIT > 1 ? (tail[0] ^ !cand0_takes_int0) : tail[0];
    assign int1_bank = ISSUE_LIMIT > 1 ? (tail[0] ^ !(cand0_takes_int0 && !int0_free)) : tail[0];
    assign mul_bank = ISSUE_LIMIT > 1 ?
        (tail[0] ^ !(bank_uop[tail[0]].kind == KIND_MUL && !bank_uop[tail[0]].no_cost)) : tail[0];
    assign div_bank = ISSUE_LIMIT > 1 ?
        (tail[0] ^ !(bank_uop[tail[0]].kind == KIND_DIV && !bank_uop[tail[0]].no_cost)) : tail[0];

    // gem5 instToWaitFor: the youngest in-flight writer of a source of the
    // access, or the youngest FENCE in flight when that is younger. The answer
    // may name one that leaves in this very cycle. The others have then left
    // too, and a tag holds an access back only while it is in flight ahead of
    // the access (writer_gone), so such an answer is no wait.
    localparam int WAIT_ON = 3; // source 0's writer, source 1's writer, the FENCE

    logic access_wait_valid;
    tag_t access_wait_tag;

    always_comb begin
        logic access_candidate; // the access's place in program order
        logic [WAIT_ON-1:0] pending;
        tag_t [WAIT_ON-1:0] pending_tag;

        access_candidate = access_bank ^ tail[0];
        pending = '0;
        pending_tag = '0;
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            if (access_candidate == 1'(j)) begin
                for (int source = 0; source < 2; source++) begin
                    pending[source] = source_pending[j][source];
                    pending_tag[source] = source_writer[j][source];
                end
            end
        end
        pending[2] = barrier_valid;
        pending_tag[2] = barrier_tag;
        // A FENCE ahead of the access in this cycle is the youngest of all.
        if (access_candidate && candidate[0].kind == KIND_FENCE) begin
            pending[2] = 1'b1;
            pending_tag[2] = issue_tag[0];
        end
        access_wait_valid = |pending;
        access_wait_tag = '0;
        for (int a = 0; a < WAIT_ON; a++) begin
            logic [WAIT_ON-1:0] younger; // pending[b] is younger than pending[a]

            for (int b = 0; b < WAIT_ON; b++) begin
                younger[b] = pending[b] && tag_offset(pending_tag[b], head) > tag_offset(pending_tag[a], head);
            end
            if (pending[a] && younger == '0) begin
                access_wait_tag = access_wait_tag | pending_tag[a];
            end
        end
    end

    // Unit pushes: fuse bank enters and computes per popped count n and dot
    // directly with eff_issues_m0/m1 so (imm_valid, imm_fault) drive only one
    // final LUT5 select on unit_push and datapath_push.
    (* keep = "true" *) logic [2:0][FU_COUNT-1:0] unit_push_imm_choices;
    (* keep = "true" *) logic [2:0][FU_COUNT-1:0] datapath_push_imm_choices;

    always_comb begin
        for (int unit = 0; unit < FU_COUNT; unit++) begin
            logic [BANKS-1:0] computes; // the unit computes the bank's micro-op
            logic [LANES:0] u_m0_vec;
            logic [LANES:0] u_m1_vec;
            logic [LANES:0] d_m0_vec;
            logic [LANES:0] d_m1_vec;
            logic from;
            logic operands_from;
            uop_t uop;

            for (int bank = 0; bank < BANKS; bank++) begin
                // A fetch fault (any_unit) occupies its unit for timing only.
                case (fu_class_of(unit))
                    FU_INT: begin
                        computes[bank] = integer_kind(bank_uop[bank].kind);
                    end

                    FU_MUL: begin
                        computes[bank] = bank_uop[bank].kind == KIND_MUL;
                    end

                    FU_DIV: begin
                        computes[bank] = bank_uop[bank].kind == KIND_DIV;
                    end

                    FU_MEM: begin
                        computes[bank] = memory_kind(bank_uop[bank].kind);
                    end

                    default: begin
                        computes[bank] = 1'b0;
                    end
                endcase
            end
            for (int n = 0; n <= LANES; n++) begin
                if (ISSUE_LIMIT == 2) begin
                    logic can_u0_m0;
                    logic can_u1_m0;
                    logic can_u0_m1;
                    logic can_u1_m1;
                    logic r0;
                    logic r1;
                    logic comp0;
                    logic comp1;

                    can_u0_m0 = picks_mem0[n].passes[0] && picks_mem0[n].takes[0][unit];
                    can_u1_m0 = picks_mem0[n].passes[0] && !picks_mem0[n].stops[0] &&
                        picks_mem0[n].passes[1] && picks_mem0[n].takes[1][unit];
                    can_u0_m1 = picks_mem1[n].passes[0] && picks_mem1[n].takes[0][unit];
                    can_u1_m1 = picks_mem1[n].passes[0] && !picks_mem1[n].stops[0] &&
                        picks_mem1[n].passes[1] && picks_mem1[n].takes[1][unit];
                    r0 = facts[0].untimed || scoreboard_ready[n][0];
                    r1 = facts[1].untimed || scoreboard_ready[n][1];
                    comp0 = computes[facts[0].bank];
                    comp1 = computes[facts[1].bank];
                    u_m0_vec[n] = (can_u0_m0 && r0) || (can_u1_m0 && r0 && r1);
                    d_m0_vec[n] = (can_u0_m0 && comp0 && r0) || (can_u1_m0 && comp1 && r0 && r1);
                    u_m1_vec[n] = (can_u0_m1 && r0) || (can_u1_m1 && r0 && r1);
                    d_m1_vec[n] = (can_u0_m1 && comp0 && r0) || (can_u1_m1 && comp1 && r0 && r1);
                end
                else begin
                    u_m0_vec[n] = plan_mem0[n].enters[0][unit] || plan_mem0[n].enters[1][unit];
                    d_m0_vec[n] = (plan_mem0[n].enters[0][unit] && computes[0]) ||
                        (plan_mem0[n].enters[1][unit] && computes[1]);
                    u_m1_vec[n] = plan_mem1[n].enters[0][unit] || plan_mem1[n].enters[1][unit];
                    d_m1_vec[n] = (plan_mem1[n].enters[0][unit] && computes[0]) ||
                        (plan_mem1[n].enters[1][unit] && computes[1]);
                end
            end
            for (int c = 0; c < 3; c++) begin
                unit_push_imm_choices[c][unit] = dot_m01(eff_issues_m0[c], eff_issues_m1[c], u_m0_vec, u_m1_vec);
                if (FAST_UNIT_MAP) begin
                    logic c0_comp;
                    logic c1_comp;

                    c0_comp = computes[tail[0]] && !bank_uop[tail[0]].no_cost;
                    c1_comp = computes[!tail[0]] && !bank_uop[!tail[0]].no_cost;
                    if (unit == 0) begin
                        datapath_push_imm_choices[c][unit] = int0_free_imm_choices[c] &&
                            ((issued_imm_choices[c][0] && c0_comp) ||
                                (issued_imm_choices[c][1] && !cand0_takes_int0 && c1_comp));
                    end
                    else if (unit == 1) begin
                        datapath_push_imm_choices[c][unit] =
                            (issued_imm_choices[c][0] && !int0_free_imm_choices[c] && c0_comp) ||
                            (issued_imm_choices[c][1] && (cand0_takes_int0 || !int0_free_imm_choices[c]) && c1_comp);
                    end
                    else if (unit == FU_MISC_INDEX) begin
                        datapath_push_imm_choices[c][unit] = 1'b0;
                    end
                    else begin
                        datapath_push_imm_choices[c][unit] =
                            (issued_imm_choices[c][0] && c0_comp) ||
                            (issued_imm_choices[c][1] && c1_comp);
                    end
                end
                else begin
                    datapath_push_imm_choices[c][unit] = dot_m01(eff_issues_m0[c], eff_issues_m1[c], d_m0_vec, d_m1_vec);
                end
            end
            from = !plan.enters[0][unit];
            unit_push[unit] = imm_valid ?
                (imm_fault ? unit_push_imm_choices[2][unit] : unit_push_imm_choices[1][unit]) :
                unit_push_imm_choices[0][unit];
            datapath_push[unit] = imm_valid ?
                (imm_fault ? datapath_push_imm_choices[2][unit] : datapath_push_imm_choices[1][unit]) :
                datapath_push_imm_choices[0][unit];
            unit_push_tag[unit] = bank_tag[from];
            if (unit == 0) begin
                operands_from = int0_bank;
            end
            else if (unit == 1 && INT_UNITS == 2) begin
                operands_from = int1_bank;
            end
            else if (unit == FU_FIRST_MUL && MUL_UNIT_COUNT == 1) begin
                operands_from = mul_bank;
            end
            else if (unit == FU_FIRST_DIV && (FU_MEM_INDEX - FU_FIRST_DIV == 1)) begin
                operands_from = div_bank;
            end
            else if (unit == FU_MEM_INDEX) begin
                operands_from = access_bank;
            end
            else begin
                operands_from = from;
            end
            uop = bank_uop[operands_from];
            datapath_operands[unit] = bank_operands[operands_from];
            int_payload[unit] = '{
                tag: bank_tag[operands_from],
                kind: uop.kind,
                pc: uop.pc,
                compressed: uop.compressed,
                imm: uop.imm,
                alu_op: uop.alu_op,
                alu_a: uop.alu_a,
                alu_b_imm: uop.alu_b_imm,
                condition: uop.condition,
                predicted_taken: uop.predicted_taken,
                predicted_target: uop.predicted_target
            };
            mul_payload[unit] = '{
                tag: bank_tag[operands_from],
                op: uop.mul_op
            };
            div_payload[unit] = '{
                tag: bank_tag[operands_from],
                op: uop.div_op
            };
        end
    end

    always_comb begin
        memory_payload.tag = bank_tag[access_bank];
        memory_payload.store = bank_uop[access_bank].kind == KIND_STORE;
        memory_payload.size = bank_uop[access_bank].size;
        memory_payload.load_unsigned = bank_uop[access_bank].load_unsigned;
        memory_payload.wait_valid = access_wait_valid;
        memory_payload.wait_tag = access_wait_tag;
        memory_offset = bank_uop[access_bank].imm;
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            stream <= '0;
            branch <= '0;
            halted <= 1'b0;
            sleeping <= 1'b0;
            pc_known <= 1'b0;
            arch_pc <= '0;
            last_prediction <= '0;
            flush_pending <= 1'b0;
        end
        else begin
            stream <= next_stream;
            flush_pending <= interrupt_take || wake_take;
            if (interrupt_take || wake_take) begin
                branch <= '0;
                branch.reason <= BRANCH_INTERRUPT;
                branch.new_stream <= next_stream;
                branch.new_prediction <= last_prediction;
                branch.target <= interrupt_take ? trap_target : arch_pc;
            end
            else if (commit_branch_valid) begin
                branch <= record_branch[commit_branch_bank];
            end
            else begin
                branch <= '0;
            end
            if (commit_halt) begin
                halted <= 1'b1;
            end
            if (interrupt_take || wake_take) begin
                sleeping <= 1'b0;
            end
            else if (commit_suspend) begin
                sleeping <= 1'b1;
            end
            for (int slot = 0; slot < COMMIT_LIMIT; slot++) begin
                if (commits[slot].valid) begin
                    pc_known <= 1'b1;
                    arch_pc <= commits[slot].pc_after;
                end
            end
            for (int n = 1; n <= LANES; n++) begin
                if (decision.popped[n]) begin
                    last_prediction <= lane_control[n - 1].prediction;
                end
            end
        end
    end

    always_comb begin
        for (int bank = 0; bank < BANKS; bank++) begin
            issue_control[bank].no_cost = bank_uop[bank].no_cost;
            issue_control[bank].memory = memory_kind(bank_uop[bank].kind);
            issue_control[bank].fault = bank_uop[bank].kind == KIND_FAULT;
            issue_control[bank].system = system_kind(bank_uop[bank].kind);
            issue_control[bank].wfi = bank_uop[bank].kind == KIND_WFI;
            issue_control[bank].resolves = integer_kind(bank_uop[bank].kind);
            issue_control[bank].predicted_taken = bank_uop[bank].predicted_taken;
            issue_control[bank].serialize_after = bank_uop[bank].serialize_after;
            issue_control[bank].prediction = bank_uop[bank].prediction;

            issue_record_meta[bank].kind = bank_uop[bank].kind;
            issue_record_meta[bank].system = system_kind(bank_uop[bank].kind);
            issue_record_meta[bank].serialize_after = bank_uop[bank].serialize_after;
            issue_record_meta[bank].predicted_taken = bank_uop[bank].predicted_taken;
            issue_record_meta[bank].pred_hits_trap = bank_uop[bank].predicted_target == trap_target;
            issue_record_meta[bank].csr_legal = csr_implemented(bank_uop[bank].csr_address) &&
                !(bank_uop[bank].csr_write && bank_uop[bank].csr_address[11:10] == 2'b11);
            issue_record_meta[bank].csr_address = bank_uop[bank].csr_address;
            issue_record_meta[bank].write_rd = bank_uop[bank].write_rd && !bank_uop[bank].any_unit;
            issue_record_meta[bank].rd_nz = bank_uop[bank].rd != '0;

            issue_entry[bank].pc = bank_uop[bank].pc;
            issue_entry[bank].instruction = bank_uop[bank].instruction;
            issue_entry[bank].compressed = bank_uop[bank].compressed;
            issue_entry[bank].prediction = bank_uop[bank].prediction;
            issue_entry[bank].tried_predict = bank_uop[bank].tried_predict;
            issue_entry[bank].predicted_taken = bank_uop[bank].predicted_taken;
            issue_entry[bank].predicted_target = bank_uop[bank].predicted_target;
            issue_entry[bank].predictor_id = bank_uop[bank].predictor_id;
            issue_entry[bank].kind = bank_uop[bank].kind;
            issue_entry[bank].system = system_kind(bank_uop[bank].kind);
            issue_entry[bank].any_unit = bank_uop[bank].any_unit;
            issue_entry[bank].write_rd = bank_uop[bank].write_rd && !bank_uop[bank].any_unit;
            issue_entry[bank].rd = bank_uop[bank].rd;
            issue_entry[bank].read_rs1 = bank_uop[bank].read_rs1;
            issue_entry[bank].rs1 = bank_uop[bank].rs1;
            issue_entry[bank].imm = bank_uop[bank].imm;
            issue_entry[bank].is_call = bank_uop[bank].is_call;
            issue_entry[bank].is_return = bank_uop[bank].is_return;
            issue_entry[bank].serialize_after = bank_uop[bank].serialize_after;
            issue_entry[bank].fault_cause = bank_uop[bank].fault_cause;
            issue_entry[bank].csr_op = bank_uop[bank].csr_op;
            issue_entry[bank].csr_immediate = bank_uop[bank].csr_immediate;
            issue_entry[bank].csr_read = bank_uop[bank].csr_read;
            issue_entry[bank].csr_write = bank_uop[bank].csr_write;
            // Only a read may name a read-only CSR (address bits [11:10] = 2'b11).
            issue_entry[bank].csr_legal = csr_implemented(bank_uop[bank].csr_address) &&
                !(bank_uop[bank].csr_write && bank_uop[bank].csr_address[11:10] == 2'b11);
            issue_entry[bank].csr_address = bank_uop[bank].csr_address;
        end
    end

    // The in-flight pointers after lanes 0..n-1 leave; decision.popped selects.
    // A stream change makes every entry that stays wrong-path; nothing issues
    // in its cycle, so tail is the new stream's first tag.
    typedef struct packed {
        tag_t head;
        logic [ISSUE_LIMIT:0][COUNT_W-1:0] count; // [i]: when i candidates issue
        logic [COUNT_W-1:0] wrong_count; // unless the stream changes
        tag_t current_tag; // unless the stream changes
        bank_row_t [BANKS-1:0] record_row; // first_row(next_cur, bank) unless the stream changes
        bank_row_t [BANKS-1:0] lane_row; // first_row(head, bank)
    } queue_front_t;

    queue_front_t [LANES:0] front_after;
    bank_row_t [BANKS-1:0] tail_row;
    tag_t [2:0] next_head_imm;
    logic [2:0][COUNT_W-1:0] next_count_imm;
    logic [2:0][COUNT_W-1:0] next_wrong_imm;
    tag_t [2:0] next_cur_imm;
    bank_row_t [2:0][BANKS-1:0] next_rec_row_imm;
    bank_row_t [2:0][BANKS-1:0] next_lane_row_imm;
    tag_t [2:0] next_tail_imm;

    always_comb begin
        logic [2:0][POP_COUNT_W-1:0] pop_c;
        logic [2:0] sc_c;

        for (int bank = 0; bank < BANKS; bank++) begin
            tail_row[bank] = first_row(tail, bank);
        end
        for (int n = 0; n <= LANES; n++) begin
            tag_t head_n;
            tag_t cur_n;

            head_n = head + tag_t'(n);
            front_after[n].head = head_n;
            for (int i = 0; i <= ISSUE_LIMIT; i++) begin
                front_after[n].count[i] = count + COUNT_W'(i - n);
            end
            if (wrong_count > COUNT_W'(n)) begin
                front_after[n].wrong_count = wrong_count - COUNT_W'(n);
                cur_n = current_tag;
            end
            else begin
                front_after[n].wrong_count = '0;
                cur_n = head_n;
            end
            front_after[n].current_tag = cur_n;
            for (int bank = 0; bank < BANKS; bank++) begin
                front_after[n].record_row[bank] = first_row(cur_n, bank);
                front_after[n].lane_row[bank] = first_row(head_n, bank);
            end
        end
        // Precompute next queue pointers for the three memory_immediate cases
        // (0=no_imm, 1=imm_ok, 2=imm_fault) so imm_valid/imm_fault select at
        // the final LUT directly in front of each register.
        pop_c[0] = pop_count_no_imm;
        pop_c[1] = pop_count_imm_ok;
        pop_c[2] = pop_count_imm_fault;
        sc_c[0] = interrupt_take || wake_take || changes_stream_no_imm;
        sc_c[1] = interrupt_take || wake_take || changes_stream_imm_ok;
        sc_c[2] = interrupt_take || wake_take || changes_stream_imm_fault;
        for (int c = 0; c < 3; c++) begin
            queue_front_t fc;
            logic [ISSUE_LIMIT:0] ic;

            fc = front_after[pop_c[c]];
            next_head_imm[c] = fc.head;
            next_wrong_imm[c] = sc_c[c] ? fc.count[0] : fc.wrong_count;
            next_cur_imm[c] = sc_c[c] ? tail : fc.current_tag;
            for (int bank = 0; bank < BANKS; bank++) begin
                next_rec_row_imm[c][bank] = sc_c[c] ? tail_row[bank] : fc.record_row[bank];
                next_lane_row_imm[c][bank] = fc.lane_row[bank];
            end
            ic = '0;
            for (int i = 0; i <= ISSUE_LIMIT; i++) begin
                ic[i] = (i == 0 ? 1'b1 : issued_imm_choices[c][i - 1]) &&
                    (i == ISSUE_LIMIT ? 1'b1 : !issued_imm_choices[c][i]);
            end
            next_count_imm[c] = '0;
            next_tail_imm[c] = tail;
            for (int i = 0; i <= ISSUE_LIMIT; i++) begin
                if (ic[i]) begin
                    next_count_imm[c] = next_count_imm[c] | fc.count[i];
                end
            end
            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                if (issued_imm_choices[c][j]) begin
                    next_tail_imm[c] = tail + tag_t'(j + 1);
                end
            end
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            head <= '0;
            tail <= '0;
            count <= '0;
            wrong_count <= '0;
            current_tag <= '0;
            record_row_r <= '0;
            lane_row_r <= '0;
        end
        else begin
            head <= imm_valid ? (imm_fault ? next_head_imm[2] : next_head_imm[1]) : next_head_imm[0];
            tail <= imm_valid ? (imm_fault ? next_tail_imm[2] : next_tail_imm[1]) : next_tail_imm[0];
            count <= imm_valid ? (imm_fault ? next_count_imm[2] : next_count_imm[1]) : next_count_imm[0];
            wrong_count <= imm_valid ? (imm_fault ? next_wrong_imm[2] : next_wrong_imm[1]) : next_wrong_imm[0];
            current_tag <= imm_valid ? (imm_fault ? next_cur_imm[2] : next_cur_imm[1]) : next_cur_imm[0];
            for (int bank = 0; bank < BANKS; bank++) begin
                record_row_r[bank] <= imm_valid ?
                    (imm_fault ? next_rec_row_imm[2][bank] : next_rec_row_imm[1][bank]) :
                    next_rec_row_imm[0][bank];
                lane_row_r[bank] <= imm_valid ?
                    (imm_fault ? next_lane_row_imm[2][bank] : next_lane_row_imm[1][bank]) :
                    next_lane_row_imm[0][bank];
            end
        end
    end

    // Both candidates' slots are free, so their flags are set up every cycle
    // whether or not they issue. A memory issue or a result names a micro-op in
    // flight, so it never meets them in one slot.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            entry_in_lsq <= '0;
            entry_done <= '0;
        end
        else begin
            for (int slot = 0; slot < TAGS; slot++) begin
                if (early_issue && memory_head.tag == tag_t'(slot)) begin
                    entry_in_lsq[slot] <= 1'b1;
                end
                for (int unit = 0; unit <= FU_MEM_INDEX; unit++) begin
                    if (unit_result[unit].valid && unit_result[unit].tag == tag_t'(slot)) begin
                        entry_done[slot] <= 1'b1;
                    end
                end
            end
            for (int bank = 0; bank < BANKS; bank++) begin
                entry_in_lsq[bank_tag[bank]] <= 1'b0;
                entry_done[bank_tag[bank]] <= !computed_kind(bank_uop[bank].kind) || bank_uop[bank].any_unit;
            end
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            reg_writer_unit <= '0;
        end
        else if (FAST_UNIT_MAP) begin
            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                if (issued[j] && mark_writes[j] && mark_rd[j] != '0) begin
                    reg_writer_unit[mark_rd[j]] <= (j == 0) ? cand0_unit : cand1_unit;
                end
            end
        end
        else begin
            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                if (issued[j] && mark_writes[j] && mark_rd[j] != '0) begin
                    reg_writer_unit[mark_rd[j]] <= issue_unit[issue_tag[j][0]];
                end
            end
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            barrier_valid <= 1'b0;
            barrier_tag <= '0;
        end
        else begin
            if (barrier_popped) begin
                barrier_valid <= 1'b0;
            end
            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                if (issued[j] && candidate[j].kind == KIND_FENCE) begin
                    barrier_valid <= 1'b1;
                    barrier_tag <= issue_tag[j];
                end
            end
        end
    end

    // Input buffer: every arriving group takes a RAM row. The next candidates
    // are the upcoming micro-ops behind those that issue; issuing an odd number
    // swaps the banks. Every slot is empty after a stream change.
    slot_t [BANKS-1:0] next_slot;
    issue_meta_t [UPCOMING-1:0] upcoming_meta;
    issue_meta_t [ISSUE_LIMIT-1:0] next_meta_p;
    logic [ISSUE_LIMIT-1:0] next_valid_p;

    always_comb begin
        issue_meta_t [UPCOMING-1:0] arriving_meta;
        issue_meta_t [UPCOMING-1:0] buffered_meta;

        arriving_meta = '0;
        arriving_meta[0] = extract_meta(group_in[!group_in_current[0] && WIDTH > 1]);
        if (WIDTH > 1) begin
            arriving_meta[1] = extract_meta(group_in[WIDTH - 1]);
        end
        for (int i = 0; i < UPCOMING; i++) begin
            if (i < ISSUE_LIMIT) begin
                buffered_meta[i] = stored_meta_p[i];
            end
            else begin
                buffered_meta[i] = stored_meta_ram[buffered[i].lane && WIDTH > 1][i - ISSUE_LIMIT];
            end
            upcoming_meta[i] = '0;
            for (int stored = 0; stored <= i; stored++) begin
                if (stored_micro_ops[stored]) begin
                    upcoming_meta[i] = arriving_meta[i - stored];
                end
            end
            if (buffered[i].valid) begin
                upcoming_meta[i] = buffered_meta[i];
            end
        end
        for (int bank = 0; bank < BANKS; bank++) begin
            for (int index = 0; index < $bits(slot_t); index++) begin
                logic [ISSUE_LIMIT:0] behind; // [i]: when i candidates issue

                behind = '0;
                for (int i = 0; i <= ISSUE_LIMIT; i++) begin
                    for (int j = 0; j < ISSUE_LIMIT; j++) begin
                        if ((tail[0] ^ 1'(i) ^ 1'(j)) == 1'(bank)) begin
                            behind[i] = upcoming[i+j][index];
                        end
                    end
                end
                if (ISSUE_LIMIT == 2) begin
                    next_slot[bank][index] = issued[1] ? behind[2] : (issued[0] ? behind[1] : behind[0]);
                end
                else begin
                    next_slot[bank][index] = issued[0] ? behind[1] : behind[0];
                end
            end
        end
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            logic [ISSUE_LIMIT:0] behind_v;

            for (int i = 0; i <= ISSUE_LIMIT; i++) begin
                behind_v[i] = upcoming[i + j].valid;
            end
            if (ISSUE_LIMIT == 2) begin
                next_valid_p[j] = issued[1] ? behind_v[2] : (issued[0] ? behind_v[1] : behind_v[0]);
            end
            else begin
                next_valid_p[j] = issued[0] ? behind_v[1] : behind_v[0];
            end
            for (int index = 0; index < $bits(issue_meta_t); index++) begin
                logic [ISSUE_LIMIT:0] behind_meta;

                for (int i = 0; i <= ISSUE_LIMIT; i++) begin
                    behind_meta[i] = upcoming_meta[i + j][index];
                end
                if (ISSUE_LIMIT == 2) begin
                    next_meta_p[j][index] = issued[1] ? behind_meta[2] : (issued[0] ? behind_meta[1] : behind_meta[0]);
                end
                else begin
                    next_meta_p[j][index] = issued[0] ? behind_meta[1] : behind_meta[0];
                end
            end
        end
    end

    // Precompute next-cycle commit-window control words, in_lsq/done flags,
    // record metadata and unit/wait distances across the three memory_immediate
    // cases so imm_valid/imm_fault select at the final LUT before each FF.
    control_t [2*LANES-1:0] next_win_ctrl;
    logic [2*LANES-1:0] next_win_in_lsq;
    logic [2*LANES-1:0] next_win_done;
    record_meta_t [LANES:0][BANKS-1:0] next_rec_meta_by_pop;
    tag_t [2:0][FU_COUNT-1:0] next_ufd_imm;
    tag_t [2:0] next_wait_off_imm;
    control_t [2:0][LANES-1:0] next_lane_ctrl_imm;
    logic [2:0][LANES-1:0] next_lane_in_lsq_imm;
    logic [2:0][LANES-1:0] next_lane_done_imm;
    record_meta_t [2:0][BANKS-1:0] next_rec_meta_imm;
    logic [LANES:0] stops_overdue; // [n]: when n lanes pop, gem5 also retires lane n, which has no result here yet
    logic [2:0] next_behind_waits_imm;

    // The loop stops at the lane behind the ones that pop, unless COMMIT_LIMIT
    // ended it before that lane.
    always_comb begin
        stops_overdue = '0;
        for (int n = 0; n < LANES; n++) begin
            logic reached;
            logic fronts;

            reached = n == 0 || lane[n > 0 ? n - 1 : 0].wrong || !lane[n > 0 ? n - 1 : 0].last_record;
            fronts = 1'b0;
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                fronts = fronts || front_lane[unit][n];
            end
            stops_overdue[n] = (lane[n].occupied && reached && fronts) && !(|{lane[n].wrong, lane[n].in_memory,
                lane_done_r[n], lane_control[n].memory, lane_control[n].fault, lane_control[n].system});
        end
    end

    always_comb begin
        logic [2:0][POP_COUNT_W-1:0] pop_c;
        logic [2:0] sc_c;

        for (int off = 0; off < 2 * LANES; off++) begin
            tag_t t;
            logic b;
            bank_row_t r;
            logic done_now;

            t = head + tag_t'(off);
            b = t[0];
            r = t[TAG_W-1:1];
            next_win_ctrl[off] = (r == issue_row[b]) ? issue_control[b] : control_ff[b][r];
            done_now = entry_done[t];
            for (int unit = 0; unit <= FU_MEM_INDEX; unit++) begin
                if (unit_result[unit].valid && unit_result[unit].tag == t) begin
                    done_now = 1'b1;
                end
            end
            if (r == issue_row[b]) begin
                next_win_in_lsq[off] = 1'b0;
                next_win_done[off] = !computed_kind(bank_uop[b].kind) || bank_uop[b].any_unit;
            end
            else begin
                next_win_in_lsq[off] = entry_in_lsq[t] || (early_issue && memory_head.tag == t);
                next_win_done[off] = done_now;
            end
        end
        for (int n = 0; n <= LANES; n++) begin
            for (int bank = 0; bank < BANKS; bank++) begin
                bank_row_t r;

                r = front_after[n].record_row[bank];
                next_rec_meta_by_pop[n][bank] = (r == issue_row[bank]) ?
                    issue_record_meta[bank] : meta_ff[bank][r];
            end
        end

        pop_c[0] = pop_count_no_imm;
        pop_c[1] = pop_count_imm_ok;
        pop_c[2] = pop_count_imm_fault;
        sc_c[0] = interrupt_take || wake_take || changes_stream_no_imm;
        sc_c[1] = interrupt_take || wake_take || changes_stream_imm_ok;
        sc_c[2] = interrupt_take || wake_take || changes_stream_imm_fault;
        for (int c = 0; c < 3; c++) begin
            next_behind_waits_imm[c] = !sc_c[c] && stops_overdue[pop_c[c]] && next_win_in_lsq[int'(pop_c[c]) + 1];
            for (int u = 0; u < FU_COUNT; u++) begin
                tag_t base_dist;

                base_dist = (!unit_stalled[u] || unit_complete_imm[c][u]) ?
                    (unit_next_front[u] - head) : unit_front_dist_r[u];
                next_ufd_imm[c][u] = base_dist - tag_t'(pop_c[c]);
            end
            next_wait_off_imm[c] = (datapath_push_imm_choices[c][FU_MEM_INDEX] ?
                (access_wait_tag - head) : wait_offset_r) - tag_t'(pop_c[c]);
            for (int k = 0; k < LANES; k++) begin
                next_lane_ctrl_imm[c][k] = next_win_ctrl[k + int'(pop_c[c])];
                next_lane_in_lsq_imm[c][k] = next_win_in_lsq[k + int'(pop_c[c])];
                next_lane_done_imm[c][k] = next_win_done[k + int'(pop_c[c])];
            end
            for (int bank = 0; bank < BANKS; bank++) begin
                next_rec_meta_imm[c][bank] = sc_c[c] ?
                    issue_record_meta[bank] : next_rec_meta_by_pop[pop_c[c]][bank];
            end
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            unit_front_dist_r <= '0;
            wait_offset_r <= '0;
            lane_control_r <= '0;
            lane_in_lsq_r <= '0;
            lane_done_r <= '0;
            behind_waits_r <= 1'b0;
            record_meta_r <= '0;
        end
        else begin
            for (int u = 0; u < FU_COUNT; u++) begin
                unit_front_dist_r[u] <= imm_valid ?
                    (imm_fault ? next_ufd_imm[2][u] : next_ufd_imm[1][u]) : next_ufd_imm[0][u];
            end
            behind_waits_r <= imm_valid ?
                (imm_fault ? next_behind_waits_imm[2] : next_behind_waits_imm[1]) : next_behind_waits_imm[0];
            wait_offset_r <= imm_valid ?
                (imm_fault ? next_wait_off_imm[2] : next_wait_off_imm[1]) : next_wait_off_imm[0];
            for (int k = 0; k < LANES; k++) begin
                lane_control_r[k] <= imm_valid ?
                    (imm_fault ? next_lane_ctrl_imm[2][k] : next_lane_ctrl_imm[1][k]) : next_lane_ctrl_imm[0][k];
                lane_in_lsq_r[k] <= imm_valid ?
                    (imm_fault ? next_lane_in_lsq_imm[2][k] : next_lane_in_lsq_imm[1][k]) : next_lane_in_lsq_imm[0][k];
                lane_done_r[k] <= imm_valid ?
                    (imm_fault ? next_lane_done_imm[2][k] : next_lane_done_imm[1][k]) : next_lane_done_imm[0][k];
            end
            for (int bank = 0; bank < BANKS; bank++) begin
                record_meta_r[bank] <= imm_valid ?
                    (imm_fault ? next_rec_meta_imm[2][bank] : next_rec_meta_imm[1][bank]) : next_rec_meta_imm[0][bank];
            end
        end
    end

    // Keep input_flush off the wide stored_meta_p and stored_slot.{row,lane}
    // clock enables: valid bits clear to 0 on input_flush, and payload fields
    // are read only while valid.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            stored_head <= '0;
            stored_tail <= '0;
            stored_slot <= '0;
            stored_meta_p <= '0;
            stored_valid_p <= '0;
        end
        else begin
            if (!interrupt_take) begin
                stored_meta_p <= next_meta_p;
                for (int bank = 0; bank < BANKS; bank++) begin
                    stored_slot[bank].row <= next_slot[bank].row;
                    stored_slot[bank].lane <= next_slot[bank].lane;
                end
            end
            if (input_flush) begin
                stored_head <= '0;
                stored_tail <= '0;
                for (int bank = 0; bank < BANKS; bank++) begin
                    stored_slot[bank].valid <= 1'b0;
                end
                stored_valid_p <= '0;
            end
            else begin
                stored_head <= next_stored_head;
                stored_tail <= tail_after;
                if (!interrupt_take) begin
                    for (int bank = 0; bank < BANKS; bank++) begin
                        stored_slot[bank].valid <= next_slot[bank].valid;
                    end
                    stored_valid_p <= next_valid_p;
                end
            end
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            stored_current <= '0;
        end
        else if (group_in_present) begin
            stored_current[stored_tail] <= group_in_current;
        end
    end

`ifndef SYNTHESIS
    // Whether a unit computes with the micro-op's rs1 or rs2 operand.
    function automatic logic takes_rs1(input uop_t uop);
        return (uop.kind == KIND_ALU && uop.alu_a == A_RS1) || uop.kind == KIND_BRANCH || uop.kind == KIND_JALR ||
            uop.kind == KIND_MUL || uop.kind == KIND_DIV || memory_kind(uop.kind);
    endfunction

    function automatic logic takes_rs2(input uop_t uop);
        return (uop.kind == KIND_ALU && !uop.alu_b_imm) || uop.kind == KIND_BRANCH || uop.kind == KIND_MUL ||
            uop.kind == KIND_DIV || uop.kind == KIND_STORE;
    endfunction

    // The RAMs have no reset. These flags follow the slots that hold live data,
    // written since they were last freed, and the checks below hold every
    // read that matters to them.
    logic [TAGS-1:0] record_written;
    logic [FU_COUNT-1:0][TAGS-1:0] result_written; // by the unit, for the micro-op that holds the tag
    logic [BUFFER_ROWS-1:0] stored_written;
    logic [TAGS-1:0] waiting_access; // a current-stream access that has not entered the memory unit

    // What can hold a younger access back, and what an access waits for.
    typedef struct packed {
        logic fence;
        logic writes;
        regidx_t rd;
        logic [1:0] reads;
        regidx_t [1:0] sources;
    } dependence_t;

    dependence_t dependences [TAGS];

    always @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            record_written <= '0;
            result_written <= '0;
            stored_written <= '0;
            waiting_access <= '0;
        end
        else begin
            if (early_issue) begin
                waiting_access[memory_head.tag] <= 1'b0;
            end
            if (stream_change_now) begin
                waiting_access <= '0;
            end
            for (int k = 0; k < LANES; k++) begin
                if (decision.leaves[k]) begin
                    record_written[lane_tag[k]] <= 1'b0;
                end
            end
            for (int unit = 0; unit <= FU_MEM_INDEX; unit++) begin
                if (unit_result[unit].valid) begin
                    result_written[unit][unit_result[unit].tag] <= 1'b1;
                end
            end
            for (int bank = 0; bank < BANKS; bank++) begin
                if (bank_issued[bank]) begin
                    record_written[bank_tag[bank]] <= 1'b1;
                    waiting_access[bank_tag[bank]] <= memory_kind(bank_uop[bank].kind);
                    dependences[bank_tag[bank]].fence <= bank_uop[bank].kind == KIND_FENCE;
                    dependences[bank_tag[bank]].writes <= bank_uop[bank].write_rd && bank_uop[bank].rd != '0;
                    dependences[bank_tag[bank]].rd <= bank_uop[bank].rd;
                    dependences[bank_tag[bank]].reads <= {bank_uop[bank].read_rs2, bank_uop[bank].read_rs1};
                    dependences[bank_tag[bank]].sources <= {bank_uop[bank].rs2, bank_uop[bank].rs1};
                    for (int unit = 0; unit < FU_COUNT; unit++) begin
                        result_written[unit][bank_tag[bank]] <= 1'b0;
                    end
                end
            end
            if (group_in_present) begin
                stored_written[stored_tail] <= 1'b1;
            end
            for (int g = 0; g < BUFFER_ROWS; g++) begin
                if (buffer_row_t'(g) < buffer_row_t'(next_stored_head - stored_head)) begin
                    stored_written[stored_head + buffer_row_t'(g)] <= 1'b0;
                end
            end
            if (input_flush) begin
                stored_written <= '0;
            end
        end
    end

    always @(posedge clk or negedge n_rst) begin
        if (n_rst && (tail != head + tag_t'(count) || current_tag != head + tag_t'(wrong_count) ||
                wrong_count > count || int'(count) > DEPTH)) begin
            $fatal(1, "execute: in-flight pointers disagree: head %0d tail %0d count %0d current %0d wrong %0d",
                head, tail, count, current_tag, wrong_count);
        end
        for (int slot = 0; slot < TAGS; slot++) begin
            if (n_rst && int'(tag_offset(tag_t'(slot), head)) < int'(count) && !record_written[slot]) begin
                $fatal(1, "execute: in-flight entry %0d was not written at issue", slot);
            end
        end
        for (int bank = 0; bank < BANKS; bank++) begin
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                if (n_rst && decision.commits[bank] && record_front[bank][unit] && entry_done[record_tag[bank]] &&
                        computed_kind(record_entry[bank].kind) && !record_entry[bank].any_unit &&
                        !result_written[unit][record_tag[bank]]) begin
                    $fatal(1, "execute: entry %0d commits without its result from unit %0d", record_tag[bank], unit);
                end
            end
            if (n_rst && bank_issued[bank] && ((takes_rs1(bank_uop[bank]) && !bank_uop[bank].read_rs1 &&
                    bank_uop[bank].rs1 != '0) || (takes_rs2(bank_uop[bank]) && !bank_uop[bank].read_rs2 &&
                    bank_uop[bank].rs2 != '0))) begin
                $fatal(1, "execute: micro-op %0d computes with a register it does not read", bank_tag[bank]);
            end
            for (int source = 0; source < 2; source++) begin
                tag_t writer;
                fu_index_t w_unit;

                writer = operand_writer[bank][source];
                w_unit = reg_writer_unit[source == 0 ? bank_uop[bank].rs1 : bank_uop[bank].rs2];
                if (n_rst && bank_issued[bank] && operand_live[bank][source] && !operand_same_cycle[bank][source] &&
                        entry_done[writer] && !result_written[w_unit][writer]) begin
                    $fatal(1, "execute: an operand reads entry %0d's result before its unit wrote it", writer);
                end
            end
            if (n_rst && stored_slot[bank].valid && !stored_written[stored_slot[bank].row]) begin
                $fatal(1, "execute: a candidate reads input-buffer row %0d, which holds nothing",
                    stored_slot[bank].row);
            end
        end
    end

    // A current-stream access at the memory unit's front that has not entered
    // the memory unit owns the head of the memory operand queue, and nothing
    // else enters the memory unit.
    logic front_access;

    assign front_access = unit_stalled[FU_MEM_INDEX] && waiting_access[memory_front_tag];

    // Full bank unit index for simulation checks when FAST_UNIT_MAP omits enter1_choices.
    fu_index_t [BANKS-1:0] sim_issue_unit;

    always_comb begin
        for (int bank = 0; bank < BANKS; bank++) begin
            sim_issue_unit[bank] = '0;
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                logic [LANES:0] e_bits;

                for (int n = 0; n <= LANES; n++) begin
                    logic use_m1;

                    use_m1 = use_req_plan && (resp_valid ? early_after_no_ready_r1[n] : early_after_no_ready_r0[n]);
                    e_bits[n] = use_m1 ? plan_mem1[n].enters[bank][unit] : plan_mem0[n].enters[bank][unit];
                end
                if (|(decision.issues & e_bits)) begin
                    sim_issue_unit[bank] = sim_issue_unit[bank] | fu_index_t'(unit);
                end
            end
        end
    end

    function automatic logic [LANES:0] first_early_bit(input logic [LANES:0] mask);
        logic [LANES:0] res;

        for (int k = 0; k <= LANES; k++) begin
            res[k] = mask[k] && !(|(mask & ~({(LANES + 1){1'b1}} << k)));
        end
        return res;
    endfunction

    always @(posedge clk or negedge n_rst) begin
        logic [LANES:0] early_one_hot;

        early_one_hot = first_early_bit(early_chain.early);
        for (int outcome = 0; outcome < OUTCOMES; outcome++) begin
            if (n_rst && outcome == int'(outcome_sel) &&
                    ((early_one_hot & {(LANES + 1){early_possible_alone}}) !=
                        (first_early_bit(request_choices[outcome].early) & {(LANES + 1){early_possible_alone}}) ||
                    (early_one_hot & {(LANES + 1){early_possible_alone}}) !=
                        (first_early_bit(final_choices[outcome].early) & {(LANES + 1){early_possible_alone}}))) begin
                $fatal(1, "execute: commit chains disagree on the early memory issue");
            end
        end
        if (n_rst && MEM_OP_LAT == 1 && memory_head_valid && memory_head.wait_valid &&
                wait_offset_r !== tag_offset(memory_head.wait_tag, head)) begin
            $fatal(1, "execute: wait_offset_r %0d disagrees with wait_tag - head %0d",
                wait_offset_r, tag_offset(memory_head.wait_tag, head));
        end
        for (int bank = 0; bank < BANKS; bank++) begin
            if (n_rst && (record_row_r[bank] != first_row(current_tag, bank) ||
                    lane_row_r[bank] != first_row(head, bank))) begin
                $fatal(1, "execute: registered bank rows disagree with head/current_tag");
            end
            if (n_rst && record_written[record_tag[bank]] &&
                    record_meta_r[bank] !== meta_ff[bank][record_row_r[bank]]) begin
                $fatal(1, "execute: record_meta_r[%0d] disagrees with meta_ff", bank);
            end
            if (n_rst && record_written[record_tag[bank]] && record_meta_r[bank].predicted_taken &&
                    record_meta_r[bank].pred_hits_trap !== (record_entry[bank].predicted_target == trap_target)) begin
                $fatal(1, "execute: pred_hits_trap[%0d] disagrees with predicted_target == trap_target", bank);
            end
        end
        for (int k = 0; k < LANES; k++) begin
            if (n_rst && lane[k].occupied &&
                    (lane_control_r[k] !== control_ff[lane_tag[k][0]][lane_tag[k][TAG_W-1:1]] ||
                     lane_in_lsq_r[k] !== entry_in_lsq[lane_tag[k]] ||
                     lane_done_r[k] !== entry_done[lane_tag[k]])) begin
                $fatal(1, "execute: registered lane[%0d] state disagrees with per-tag arrays", k);
            end
        end
        for (int u = 0; u < INT_UNITS; u++) begin
            if (n_rst && unit_stalled[u] && result_written[u][unit_front[u]] &&
                    (front_has_branch_r[u] !== (front_outcome[u].reason != BRANCH_NONE) ||
                     front_changes_r[u] !== branch_changes_stream(front_outcome[u].reason))) begin
                $fatal(1, "execute: registered front outcome flags disagree for int unit %0d", u);
            end
        end
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            int bank;

            bank = (BANKS > 1) ? int'(issue_tag[j][0]) : 0;
            if (n_rst && stored_valid_p[j] != stored_slot[bank].valid) begin
                $fatal(1, "execute: stored_valid_p[%0d] disagrees with stored_slot[%0d]", j, bank);
            end
            if (n_rst && stored_slot[bank].valid &&
                    stored_meta_p[j] != extract_meta(stored_uop[bank][stored_slot[bank].lane && WIDTH > 1])) begin
                $fatal(1, "execute: stored_meta_p[%0d] disagrees with stored_uop[%0d]", j, bank);
            end
        end
        if (n_rst && memory_immediate.valid && memory_response.valid) begin
            $fatal(1, "execute: memory_immediate and memory_response are valid together");
        end
        if (n_rst && (|(decision.issues & (early_after ^ {(LANES + 1){early_issue}})))) begin
            $fatal(1, "execute: issue is planned with early memory issue %0d, commit decides %0d",
                |(decision.issues & early_after), early_issue);
        end
        if (n_rst && front_access && (!memory_head_valid || memory_head.tag != memory_front_tag)) begin
            $fatal(1, "execute: memory unit front %0d has no memory operand queue head (valid %0d, tag %0d)",
                memory_front_tag, memory_head_valid, memory_head.tag);
        end
        // gem5 lets an access into the memory unit in a loop iteration that
        // finds no producer of its sources and no FENCE in flight ahead of it.
        for (int iteration = 0; iteration <= LANES; iteration++) begin
            for (int ahead = iteration; ahead < int'(tag_offset(memory_head.tag, head)); ahead++) begin
                dependence_t older;
                dependence_t access_needs;
                logic holds;

                older = dependences[head + tag_t'(ahead)];
                access_needs = dependences[memory_head.tag];
                holds = older.fence;
                for (int source = 0; source < 2; source++) begin
                    if (older.writes && access_needs.reads[source] && access_needs.sources[source] == older.rd) begin
                        holds = 1'b1;
                    end
                end
                if (n_rst && memory_request_ready && early_possible_alone && early_one_hot[iteration] && holds) begin
                    $fatal(1, "execute: access %0d enters the memory unit ahead of entry %0d, which holds it back",
                        memory_head.tag, head + tag_t'(ahead));
                end
            end
        end
        if (n_rst && memory_result.valid && commit_bus.valid && memory_result.tag != commit_bus.tag &&
                !entry_done[commit_bus.tag]) begin
            $fatal(1, "execute: load %0d commits without its result while memory_result carries load %0d",
                commit_bus.tag, memory_result.tag);
        end
        if (n_rst && early_possible && !front_access) begin
            $fatal(1, "execute: entry %0d could enter the memory unit without waiting for it", memory_front_tag);
        end
        for (int u = 0; u < FU_COUNT; u++) begin
            if (n_rst && unit_stalled[u] && unit_front_dist_r[u] !== tag_t'(unit_front[u] - head)) begin
                $fatal(1, "execute: unit_front_dist_r[%0d] %0d disagrees with unit_front - head %0d",
                    u, unit_front_dist_r[u], tag_t'(unit_front[u] - head));
            end
        end
        if (n_rst && can_reserve != (input_flush || int'(buffer_row_t'(tail_after - next_stored_head)) < BUFFER)) begin
            $fatal(1, "execute: can_reserve %0d with %0d groups left in the input buffer", can_reserve,
                buffer_row_t'(tail_after - next_stored_head));
        end
        if (n_rst && group_in_present && buffer_row_t'(stored_tail - stored_head) == buffer_row_t'(BUFFER)) begin
            $fatal(1, "execute: group_in arrived without a reserved input-buffer slot");
        end
        if (n_rst && group_in_present && buffered[0].valid && group_in_current == '0 && !input_flush) begin
            $fatal(1, "execute: group_in holds only wrong-stream micro-ops behind a current-stream one");
        end
        for (int bank = 0; bank < BANKS; bank++) begin
            for (int source = 0; source < 2; source++) begin
                if (n_rst && bank_issued[bank] && operand_same_cycle[bank][source] &&
                        cand0_unit != sim_issue_unit[operand_writer[bank][source][0]]) begin
                    $fatal(1, "execute: cand0_unit %0d disagrees with issue_unit %0d",
                        cand0_unit, sim_issue_unit[operand_writer[bank][source][0]]);
                end
            end
            if (n_rst && decision.commits[bank] && !decision.traps[bank] && record_entry[bank].kind == KIND_CSR &&
                    record_entry[bank].write_rd && !record_entry[bank].serialize_after) begin
                $fatal(1, "execute: a CSR micro-op without serialize_after has no path to its consumers");
            end
        end
        // The shared scoreboard queries the arriving group even when an
        // older buffered group issues. Check the writers selected for issue.
        if (n_rst && FAST_UNIT_MAP && issued[0] && mark_writes[0] && mark_rd[0] != '0 &&
                cand0_unit != sim_issue_unit[tail[0]]) begin
            $fatal(1, "execute: cand0_unit %0d disagrees with sim_issue_unit %0d",
                cand0_unit, sim_issue_unit[tail[0]]);
        end
        if (n_rst && FAST_UNIT_MAP && issued[1] && mark_writes[1] && mark_rd[1] != '0 &&
                cand1_unit != sim_issue_unit[!tail[0]]) begin
            $fatal(1, "execute: cand1_unit %0d disagrees with sim_issue_unit %0d",
                cand1_unit, sim_issue_unit[!tail[0]]);
        end
        if (n_rst && INT_UNITS == 2 && datapath_push[1] && int1_bank != !plan.enters[0][1]) begin
            $fatal(1, "execute: int1_bank %0d disagrees with plan bank %0d", int1_bank, !plan.enters[0][1]);
        end
    end
`endif
endmodule
`endif // EXECUTE_SV
