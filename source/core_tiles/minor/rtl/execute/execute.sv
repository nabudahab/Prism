`ifndef EXECUTE_SV
`define EXECUTE_SV
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"
`include "register_file_if.vh"
`include "register_file.sv"
`include "fu_pipeline.sv"
`include "operand_queue.sv"
`include "lut_ram.sv"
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
// micro-op lives in distributed RAMs without reset, split in two banks by tag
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
(
    input logic clk,
    input logic n_rst,
    input uop_group_t group_in, // decode's registered group
    output logic can_reserve, // gem5 inputBuffer.canReserve() after this cycle's pops
    output branch_t branch, // registered at the end of the commit cycle, else BRANCH_NONE
    output stream_t stream, // current stream number
    output memory_fire_t memory_request,
    output logic memory_request_first, // the request precedes this cycle's response pop in commit order
    input logic memory_request_ready,
    input memory_response_t memory_response,
    input memory_response_t memory_immediate,
    output logic memory_commit,
    output logic memory_discard,
    input result_t memory_result,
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

    tag_t head;
    tag_t tail; // the next micro-op's tag: head + count
    logic [COUNT_W-1:0] count;
    logic [COUNT_W-1:0] wrong_count; // the oldest wrong_count entries predate the current stream
    tag_t current_tag; // the oldest current-stream entry: head + wrong_count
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
    result_t commit_bus;
    result_t [BUS_COUNT-1:0] settled_buses;
    result_t [BUS_COUNT-1:0] buses;

    // A load's value is on memory_result no later than its commit, except that
    // a load the memory unit completes as it is placed has it on commit_bus
    // only. The memory unit drives no other load's result in that cycle (lsq
    // contract, checked below), so one bus carries both. Which loads commit is
    // known last: settled_buses are the buses without commit_bus.
    always_comb begin
        for (int index = 0; index < FU_MEM_INDEX; index++) begin
            settled_buses[index] = unit_result[index];
        end
        settled_buses[FU_MEM_INDEX] = memory_result;
        buses = settled_buses;
        if (!memory_result.valid) begin
            buses[FU_MEM_INDEX] = commit_bus;
        end
    end

    for (genvar unit_index = 0; unit_index < FU_COUNT; unit_index++) begin : units
        if (unit_index < FU_FIRST_MUL) begin : integer_unit
            int_unit datapath (
                .clk(clk),
                .n_rst(n_rst),
                .flush(flush_units),
                .push(datapath_push[unit_index]),
                .push_operation(int_payload[unit_index]),
                .push_operands(datapath_operands[unit_index]),
                .buses(buses),
                .load_result(memory_result),
                .result(unit_result[unit_index]),
                .outcome(unit_outcome[unit_index])
            );
        end
        else if (unit_index < FU_FIRST_DIV) begin : multiply_unit
            mul_unit datapath (
                .clk(clk),
                .n_rst(n_rst),
                .flush(flush_units),
                .push(datapath_push[unit_index]),
                .push_operation(mul_payload[unit_index]),
                .push_operands(datapath_operands[unit_index]),
                .buses(buses),
                .load_result(memory_result),
                .result(unit_result[unit_index])
            );
            assign unit_outcome[unit_index] = '0;
        end
        else if (unit_index < FU_MEM_INDEX) begin : divide_unit
            div_unit datapath (
                .clk(clk),
                .n_rst(n_rst),
                .flush(flush_units),
                .push(datapath_push[unit_index]),
                .push_operation(div_payload[unit_index]),
                .push_operands(datapath_operands[unit_index]),
                .buses(buses),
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
    logic early_issue;

    operand_queue #(
        .DEPTH(MEM_OP_LAT),
        .payload_t(memory_operation_t),
        .ADD_OFFSET(1'b1)
    ) memory_waiting (
        .clk(clk),
        .n_rst(n_rst),
        .flush(flush_units),
        .push(datapath_push[FU_MEM_INDEX]),
        .push_payload(memory_payload),
        .push_operands(datapath_operands[FU_MEM_INDEX]),
        .push_offset(memory_offset),
        .buses(buses),
        .bypass('0),
        .pop(early_issue),
        .head_valid(memory_head_valid),
        .head_ready(memory_head_ready),
        .head_payload(memory_head),
        .head_values(memory_operands)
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
    // control word and, in each bank, the oldest current-stream entry. Structs
    // go through lut_ram, whose header says why.
    localparam int LANE_READS = (LANES + BANKS - 1) / BANKS; // window lanes a bank can hold
    localparam int COPY_READS = 4; // the most readers of one lut_ram
    localparam int CONTROL_COPIES = (LANE_READS + COPY_READS - 1) / COPY_READS;

    bank_row_t [BANKS-1:0] issue_row;
    entry_t [BANKS-1:0] issue_entry;
    control_t [BANKS-1:0] issue_control;
    fu_index_t [BANKS-1:0] issue_unit;
    entry_t [BANKS-1:0] record_entry;
    tag_t [BANKS-1:0] record_tag;
    control_t [BANKS-1:0][LANE_READS-1:0] control_read;
    tag_t [BANKS-1:0][1:0] operand_writer; // writer of each issue bank's rs1 and rs2
    fu_index_t [BANKS-1:0][BANKS-1:0][1:0] unit_read; // [bank of the writer][issue bank][source]

    for (genvar bank = 0; bank < BANKS; bank++) begin : records
        (* ram_style = "distributed" *) fu_index_t units_taken [BANK_ROWS];
        bank_row_t lane_row;
        bank_row_t [LANE_READS-1:0] control_row;
        bank_row_t record_row;

        always_ff @(posedge clk) begin
            units_taken[issue_row[bank]] <= issue_unit[bank];
        end

        assign lane_row = first_row(head, bank);
        assign record_row = first_row(current_tag, bank);
        assign record_tag[bank] = {record_row, 1'(bank)};
        for (genvar index = 0; index < LANE_READS; index++) begin : lanes
            assign control_row[index] = lane_row + bank_row_t'(index);
        end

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

        for (genvar copy = 0; copy < CONTROL_COPIES; copy++) begin : control_copies
            localparam int FIRST = copy * COPY_READS;
            localparam int READERS = LANE_READS - FIRST < COPY_READS ? LANE_READS - FIRST : COPY_READS;

            lut_ram #(
                .WIDTH($bits(control_t)),
                .ADDRESS_WIDTH(TAG_W - 1),
                .READ_PORTS(READERS)
            ) controls (
                .clk(clk),
                .write_enable(1'b1),
                .write_address(issue_row[bank]),
                .write_data(issue_control[bank]),
                .read_address(control_row[FIRST +: READERS]),
                .read_data(control_read[bank][FIRST +: READERS])
            );
        end

        for (genvar reader = 0; reader < BANKS; reader++) begin : operand_units
            for (genvar source = 0; source < 2; source++) begin : sources
                assign unit_read[bank][reader][source] = units_taken[operand_writer[reader][source][TAG_W-1:1]];
            end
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
    word_t [BANKS-1:0][1:0][FU_COUNT-1:0] result_read; // [issue bank][source][unit]

    for (genvar unit_index = 0; unit_index < FU_COUNT; unit_index++) begin : results
        if (unit_index <= FU_MEM_INDEX) begin : computed
            for (genvar reader = 0; reader < BANKS; reader++) begin : copies
                (* ram_style = "distributed" *) word_t values [TAGS];

                always_ff @(posedge clk) begin
                    if (unit_result[unit_index].valid) begin
                        values[unit_result[unit_index].tag] <= unit_result[unit_index].value;
                    end
                end

                for (genvar source = 0; source < 2; source++) begin : sources
                    assign result_read[reader][source][unit_index] = values[operand_writer[reader][source]];
                end
                if (reader == 0 && unit_index != FU_MEM_INDEX) begin : commit_read
                    assign front_value[unit_index] = values[unit_front[unit_index]];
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
    logic [LANES-1:0] oldest_current; // one-hot: lane wrong_count, if it is in the window
    logic [FU_COUNT-1:0][LANES-1:0] front_lane; // lane k is at the front of the unit's token pipeline
    tag_t memory_front_tag;
    logic early_possible; // the memory unit's front can early-issue, producers aside
    // One-hot or zero: the early memory issue happens in the loop iteration of
    // lane k, or after the last lane for [LANES], if the loop gets there.
    logic [LANES:0] early_at;
    logic [LANES:0] early_alone; // early_at in a cycle without a memory response
    logic full_loop; // instructions commit, not only memory responses

    for (genvar k = 0; k < LANES; k++) begin : commit_lanes
        assign lane_tag[k] = head + tag_t'(k);
        assign lane_control[k] = control_read[lane_tag[k][0]][k / BANKS];
        assign oldest_current[k] = wrong_count == COUNT_W'(k);
        for (genvar unit_index = 0; unit_index < FU_COUNT; unit_index++) begin : fronts
            assign front_lane[unit_index][k] = unit_stalled[unit_index] && unit_front[unit_index] == lane_tag[k];
        end
    end

    // The memory operand queue holds exactly the current-stream accesses that
    // have not entered the memory unit, so a ready queue head that is also the
    // unit's front may enter it.
    always_comb begin
        memory_front_tag = unit_front[FU_MEM_INDEX];
        early_possible = unit_stalled[FU_MEM_INDEX] && memory_head_ready && memory_head.tag == memory_front_tag &&
            memory_request_ready;
    end

    always_comb begin
        logic system_seen;
        logic branch_seen;

        system_seen = 1'b0;
        branch_seen = 1'b0;
        for (int k = 0; k < LANES; k++) begin
            control_t control;
            logic [FU_COUNT-1:0] fronts;
            logic leaves; // no-cost or at its unit's front, and not in the memory unit
            logic has_branch; // committing without a trap sends branch information
            logic [INT_UNITS-1:0] branches; // the outcome of the integer unit it fronts
            logic [INT_UNITS-1:0] changes;

            control = lane_control[k];
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                fronts[unit] = front_lane[unit][k];
            end
            for (int unit = 0; unit < INT_UNITS; unit++) begin
                branches[unit] = front_lane[unit][k] && front_outcome[unit].reason != BRANCH_NONE;
                changes[unit] = front_lane[unit][k] && branch_changes_stream(front_outcome[unit].reason);
            end
            has_branch = control.serialize_after || (control.resolves ? |branches : control.predicted_taken);
            lane[k].occupied = count > COUNT_W'(k);
            lane[k].wrong = wrong_count > COUNT_W'(k);
            lane[k].in_memory = entry_in_lsq[lane_tag[k]];
            // Whether the micro-op leaves is the late part of each class.
            leaves = !lane[k].in_memory && (control.no_cost || (|fronts));
            lane[k].access = leaves && (!lane[k].wrong && control.memory);
            lane[k].discard = leaves && lane[k].wrong;
            lane[k].fault = leaves && (!lane[k].wrong && control.fault);
            lane[k].system = leaves && (!lane[k].wrong && control.system);
            lane[k].done = leaves && ((!lane[k].wrong && entry_done[lane_tag[k]]) &&
                !(control.memory || control.fault || control.system));
            lane[k].wfi = control.wfi;
            lane[k].response = lane[k].in_memory && (memory_response.valid && memory_response.tag == lane_tag[k]);
            lane[k].memory_front = early_possible && front_lane[FU_MEM_INDEX][k];
            lane[k].changes_stream = control.serialize_after ||
                (control.resolves ? |changes : control.predicted_taken);
            lane[k].last_record = k >= COMMIT_LIMIT - 1 && |(oldest_current & (LANES'(1) << (k - (COMMIT_LIMIT - 1))));
            lane[k].system_before = system_seen;
            lane[k].branch_before = branch_seen;
            if (lane[k].occupied && !lane[k].wrong) begin
                system_seen = system_seen || control.system;
                branch_seen = branch_seen || has_branch;
            end
        end
    end

    // The entry behind the window. It stays in this cycle, but when every lane
    // has left, gem5's loop takes its memory answer, and ends there if that
    // makes the COMMIT_LIMIT-th record or a trap. No access then enters the
    // memory unit behind it.
    logic next_ends;

    always_comb begin
        tag_t next_tag;
        logic next_answered;

        next_tag = head + tag_t'(LANES);
        next_answered = entry_in_lsq[next_tag] && (memory_response.valid && memory_response.tag == next_tag);
        next_ends = next_answered && (wrong_count == COUNT_W'(LANES - (COMMIT_LIMIT - 1)) ||
            (memory_response.fault && wrong_count <= COUNT_W'(LANES)));
    end

    // gem5 issues the memory unit's front into the memory unit, at most once
    // per cycle, in the first loop iteration that finds its producers gone
    // (head.execSeqNum > m.instToWaitFor) and takes no memory response. An
    // early issue after a system micro-op of the same cycle is not taken:
    // every such micro-op ends the loop, makes younger accesses wrong-path, or
    // (FENCE) holds younger accesses through their barrier wait.
    always_comb begin
        tag_t wait_offset;
        logic writer_gone; // the awaited writer is not in flight ahead of the access
        logic [LANES:0] open; // the iteration can take the early issue
        logic [LANES:0] open_alone;

        wait_offset = tag_offset(memory_head.wait_tag, head);
        writer_gone = !memory_head.wait_valid || wait_offset >= tag_offset(memory_front_tag, head);
        for (int k = 0; k < LANES; k++) begin
            open_alone[k] = (lane[k].occupied && !lane[k].system_before) && (writer_gone || wait_offset < tag_t'(k));
            open[k] = open_alone[k] && !lane[k].response;
        end
        open_alone[LANES] = int'(count) > LANES && (writer_gone || int'(wait_offset) < LANES) &&
            !(lane[LANES-1].system_before || (!lane[LANES-1].wrong && lane_control[LANES-1].system));
        open[LANES] = open_alone[LANES] && !next_ends;
        for (int k = 0; k <= LANES; k++) begin
            early_at[k] = (early_possible && full_loop) && (open[k] && !(|(open & ~({(LANES + 1){1'b1}} << k))));
            early_alone[k] = (early_possible && full_loop) &&
                (open_alone[k] && !(|(open_alone & ~({(LANES + 1){1'b1}} << k))));
        end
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
        input logic enabled,
        input logic instructions,
        input logic [LANES:0] early_lane, // where the early issue happens; zero without instructions
        input logic response_fault,
        input logic immediate_valid,
        input logic immediate_fault,
        input system_response_t answer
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

            by_response[k] = lanes[k].response && !immediate_valid;
            issued_early = |(early_lane & ~({(LANES + 1){1'b1}} << (k + 1)));
            by_immediate[k] = (mode != CHAIN_EARLY && immediate_valid) && issued_early &&
                (lanes[k].access && lanes[k].memory_front);
            // One system micro-op per cycle. WFI waits while this cycle
            // already carries branch information (gem5 isQuiesce).
            requests[k] = (mode != CHAIN_EARLY && instructions) && lanes[k].system &&
                !(lanes[k].system_before || (lanes[k].wfi && lanes[k].branch_before));
            by_system = requests[k] && (mode == CHAIN_FULL && answer.done);
            ends = !lanes[k].wrong && (lanes[k].changes_stream || lanes[k].last_record);
            pops[k] = lanes[k].occupied && (|{by_response[k], by_immediate[k], by_system,
                instructions && (|{lanes[k].discard, lanes[k].fault, lanes[k].done})});
            traps[k] = (lanes[k].occupied && !lanes[k].wrong) && (|{by_response[k] && response_fault,
                by_immediate[k] && immediate_fault, by_system && answer.exception, instructions && lanes[k].fault});
            steps[k] = (lanes[k].occupied && !ends) && (|{by_response[k] && (lanes[k].wrong || !response_fault),
                by_immediate[k] && !immediate_fault,
                by_system && !(|{answer.exception, answer.redirect, answer.suspend, answer.halt}),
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

    // memory_immediate, the last of the memory unit's answers to settle,
    // reaches commit through a final select between evaluations for each of
    // its outcomes, so its depth adds only the select.
    localparam int OUTCOMES = 3;
    localparam int OUTCOME_NONE = 0; // no immediate answer
    localparam int OUTCOME_ACCEPTED = 1;
    localparam int OUTCOME_FAULTED = 2;

    logic interrupt_take; // gem5 takeInterrupt: no commit or issue this cycle
    logic wake_take; // a WFI sleep ends without an interrupt: refetch from arch_pc
    logic loop_enabled;
    chain_t early_chain;
    chain_t [OUTCOMES-1:0] request_choices;
    chain_t [OUTCOMES-1:0] final_choices;

    assign interrupt_take = interrupt_pending && memory_idle && pc_known && !halted;
    assign wake_take = sleeping && wake_pending && !interrupt_pending && !halted;
    // An interrupt that waits for device accesses lets only memory responses
    // commit; a taken interrupt stops commit. gem5's commit gate: commit does
    // not run while the head waits in the memory unit for its response.
    assign full_loop = !interrupt_pending || (memory_idle && !pc_known);
    assign loop_enabled = !(wake_take || halted || (interrupt_pending && memory_idle && pc_known)) &&
        !(lane[0].occupied && lane[0].in_memory && !lane[0].response);

    // The three evaluations differ only at the early-issued access and the
    // system micro-op; each lives in its own block because memory_request
    // depends on the first and system_request on the second.
    always_comb begin
        early_chain = commit_chain(CHAIN_EARLY, lane, loop_enabled, full_loop, early_at, memory_response.fault,
            1'b0, 1'b0, '0);
    end

    always_comb begin
        for (int outcome = 0; outcome < OUTCOMES; outcome++) begin
            request_choices[outcome] = commit_chain(CHAIN_REQUEST, lane, loop_enabled, full_loop,
                outcome == OUTCOME_NONE ? early_at : early_alone, memory_response.fault, outcome != OUTCOME_NONE,
                outcome == OUTCOME_FAULTED, '0);
        end
    end

    always_comb begin
        for (int outcome = 0; outcome < OUTCOMES; outcome++) begin
            final_choices[outcome] = commit_chain(CHAIN_FULL, lane, loop_enabled, full_loop,
                outcome == OUTCOME_NONE ? early_at : early_alone, memory_response.fault, outcome != OUTCOME_NONE,
                outcome == OUTCOME_FAULTED, system_response);
        end
    end

    // Issue is planned for every popped count n before the loop has run, and
    // the plan needs to know whether the memory unit's front leaves early.
    // With n lanes popped and no stream change, the loop has passed every lane
    // before n-1, and lane n-1 too unless its record is the cycle's last or a
    // trap (one to a correctly predicted handler keeps the stream). A lane
    // that pops through memory_immediate follows the early issue, and early_at
    // has no lane behind a system micro-op, so neither answer matters here.
    logic [LANES:0] early_after; // [n]: meaningful when exactly n lanes pop without a stream change

    always_comb begin
        for (int n = 0; n <= LANES; n++) begin
            logic stopped;

            stopped = 1'b0;
            if (n > 0) begin
                stopped = !lane[n-1].wrong && (|{lane[n-1].last_record, lane[n-1].fault,
                    lane[n-1].response && memory_response.fault});
            end
            early_after[n] = loop_enabled &&
                ((|(early_at & ~({(LANES + 1){1'b1}} << n))) || (early_at[n] && !stopped));
        end
    end

    // Early memory issue (gem5 executeMemRefInst from commit): the memory
    // unit's front enters the memory unit with its registered operands.
    assign early_issue = |early_chain.early;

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
    // placed. The iterations before the early issue are the same in every
    // chain, so the early one decides.
    always_comb begin
        logic popped;

        popped = 1'b0;
        memory_request_first = 1'b0;
        for (int k = 0; k < LANES; k++) begin
            if (early_chain.early[k]) begin
                memory_request_first = !popped;
            end
            if (early_chain.by_response[k]) begin
                popped = 1'b1;
            end
        end
        if (early_chain.early[LANES]) begin
            memory_request_first = !popped;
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
            if (integer_kind(record_entry[bank].kind)) begin
                record_outcome[bank] = unit_outcomes;
            end
            else begin
                record_outcome[bank].next_pc = sequential_pc(record_entry[bank].pc, record_entry[bank].compressed);
                record_outcome[bank].taken = 1'b0;
                record_outcome[bank].reason = record_entry[bank].predicted_taken ? BRANCH_BAD_PREDICTION : BRANCH_NONE;
            end
        end
    end

    // The access that can commit this cycle. memory_immediate and
    // memory_response are never valid together.
    memory_response_t access;

    assign access = memory_immediate.valid ? memory_immediate : memory_response;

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
    logic older_retires; // the older record is a retirement

    typedef struct packed {
        logic valid; // of system_request
        logic older_retires;
        logic [RETIRE_W-1:0] retired_before;
    } request_decision_t;

    request_decision_t [OUTCOMES-1:0] request_decisions;
    request_decision_t request_decision;

    always_comb begin
        for (int outcome = 0; outcome < OUTCOMES; outcome++) begin
            logic [LANES-1:0] retires;

            retires = request_choices[outcome].commit & ~request_choices[outcome].trap;
            request_decisions[outcome].valid = |request_choices[outcome].system;
            request_decisions[outcome].older_retires = |(retires & oldest_current);
            request_decisions[outcome].retired_before = RETIRE_W'(|(retires & record_lane[0])) +
                RETIRE_W'(|(retires & record_lane[1]));
        end
        if (!memory_immediate.valid) begin
            request_decision = request_decisions[OUTCOME_NONE];
        end
        else if (memory_immediate.fault) begin
            request_decision = request_decisions[OUTCOME_FAULTED];
        end
        else begin
            request_decision = request_decisions[OUTCOME_ACCEPTED];
        end
    end

    assign first_is_system = record_entry[first_bank].system;
    assign system_bank = (COMMIT_LIMIT > 1 && !first_is_system) ? !first_bank : first_bank;
    assign system_entry = record_entry[system_bank];
    assign older_entry = record_entry[first_bank];
    assign older_retires = request_decision.older_retires;
    assign retired_before = request_decision.retired_before;

    always_comb begin
        logic reads_older; // rs1 is the older record's rd

        system_request.valid = request_decision.valid;
        system_request.kind = system_entry.kind;
        system_request.pc = system_entry.pc;
        system_request.instruction = system_entry.instruction;
        system_request.compressed = system_entry.compressed;
        system_request.csr_op = system_entry.csr_op;
        system_request.csr_read = system_entry.csr_read;
        system_request.csr_write = system_entry.csr_write;
        system_request.csr_address = system_entry.csr_address;
        system_request.csr_legal = system_entry.csr_legal;
        // Whether the older record retires, and a load's value, settle last.
        reads_older = (!system_entry.csr_immediate && system_entry.read_rs1) &&
            (older_entry.write_rd && older_entry.rd == system_entry.rs1);
        if (reads_older && older_retires) begin
            system_request.operand = older_entry.kind == KIND_LOAD ? access.load_value : record_value[first_bank];
        end
        else if (system_entry.csr_immediate) begin
            system_request.operand = {27'b0, system_entry.imm[4:0]};
        end
        else if (!system_entry.read_rs1) begin
            system_request.operand = '0;
        end
        else begin
            system_request.operand = registers_if.read_data[SYSTEM_READ_PORT];
        end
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

            info = record_entry[bank];
            record_access[bank] = memory_kind(info.kind);
            record_system[bank] = info.system;
            record_traps_alone[bank] = info.kind == KIND_FAULT || (info.system && system_response.exception);

            // gem5 tryToBranch with a fault: a serialize-after micro-op forces
            // the stream change (gem5's isFault() is the fetch fault only,
            // which never has serialize_after); otherwise a taken prediction
            // of the handler address counts as correct.
            if (info.serialize_after || !info.predicted_taken) begin
                record_trap_reason[bank] = BRANCH_UNPREDICTED;
            end
            else if (info.predicted_target == trap_target) begin
                record_trap_reason[bank] = BRANCH_CORRECT;
            end
            else begin
                record_trap_reason[bank] = BRANCH_BAD_TARGET;
            end
            if (info.system && system_response.halt) begin
                record_retire_reason[bank] = BRANCH_HALT;
            end
            else if (info.system && system_response.suspend) begin
                record_retire_reason[bank] = BRANCH_SUSPEND;
            end
            else if (info.serialize_after || (info.system && system_response.redirect)) begin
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
    decision_t [OUTCOMES-1:0] decision_choices;
    decision_t decision;

    always_comb begin
        for (int bank = 0; bank < BANKS; bank++) begin
            for (int n = 0; n <= LANES; n++) begin
                record_within[bank][n] = |(record_lane[bank] & ~({LANES{1'b1}} << n));
            end
        end
        for (int outcome = 0; outcome < OUTCOMES; outcome++) begin
            chain_t loop;
            logic access_fault;
            logic [BANKS-1:0] trapped; // the bank's record traps if it is produced
            logic [BANKS-1:0] changes; // the bank's record changes stream if it is produced
            logic [LANES+1:0] prefix; // prefix[n]: lanes 0..n-1 leave
            logic [LANES:0] changed; // one of lanes 0..n-1 changes stream
            logic [LANES-1:0] answered; // lanes popped through the memory unit's answer
            logic answer_retires_load; // unless the loop discards the lane or does not get to it

            loop = final_choices[outcome];
            access_fault = outcome == OUTCOME_NONE ? memory_response.fault : outcome == OUTCOME_FAULTED;
            for (int bank = 0; bank < BANKS; bank++) begin
                trapped[bank] = record_traps_alone[bank] || (record_access[bank] && access_fault);
                changes[bank] = trapped[bank] ? branch_changes_stream(record_trap_reason[bank]) :
                    branch_changes_stream(record_retire_reason[bank]);
                decision_choices[outcome].commits[bank] = |(loop.commit & record_lane[bank]);
                decision_choices[outcome].traps[bank] = decision_choices[outcome].commits[bank] && trapped[bank];
                decision_choices[outcome].branches[bank] = decision_choices[outcome].commits[bank] &&
                    (trapped[bank] || record_retire_reason[bank] != BRANCH_NONE);
            end
            prefix = {1'b0, loop.pop, 1'b1};
            for (int n = 0; n <= LANES; n++) begin
                changed[n] = (changes[0] && record_within[0][n]) || (changes[1] && record_within[1][n]);
                decision_choices[outcome].popped[n] = prefix[n] && !prefix[n + 1];
                decision_choices[outcome].issues[n] = prefix[n] && !prefix[n + 1] && !changed[n];
            end
            answered = loop.by_response | loop.by_immediate;
            decision_choices[outcome].leaves = loop.pop;
            decision_choices[outcome].changes_stream = |(decision_choices[outcome].commits & changes);
            answer_retires_load = !access_fault &&
                !(outcome == OUTCOME_NONE ? memory_response.store : memory_head.store);
            decision_choices[outcome].load_retires = |(answered & loop.commit & {LANES{answer_retires_load}});
            decision_choices[outcome].memory_commit = |(answered & loop.commit);
            decision_choices[outcome].memory_discard = |(answered & ~loop.commit);
            decision_choices[outcome].retired =
                RETIRE_W'(decision_choices[outcome].commits[0] && !trapped[0]) +
                RETIRE_W'(decision_choices[outcome].commits[1] && !trapped[1]);
        end
        if (!memory_immediate.valid) begin
            decision = decision_choices[OUTCOME_NONE];
        end
        else if (memory_immediate.fault) begin
            decision = decision_choices[OUTCOME_FAULTED];
        end
        else begin
            decision = decision_choices[OUTCOME_ACCEPTED];
        end
    end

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
                record[bank].rd_value = access.load_value;
            end
            else if (info.kind == KIND_CSR) begin
                record[bank].rd_value = system_response.value;
            end
            else begin
                record[bank].rd_value = record_value[bank];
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
    logic commit_branch_valid;
    logic commit_branch_bank;

    always_comb begin
        commits = '0;
        for (int slot = 0; slot < COMMIT_LIMIT; slot++) begin
            logic bank;

            bank = slot == 0 ? first_bank : !first_bank;
            commits[slot] = record[bank];
            commits[slot].valid = decision.commits[bank];
        end
        retire_count = decision.retired;
        trap = record_trap[decision.traps[1]];
        trap.valid = |decision.traps;
        if (interrupt_take) begin
            commits[0] = '0;
            commits[0].valid = 1'b1;
            commits[0].pc = arch_pc;
            commits[0].pc_after = trap_target;
            commits[0].trap = 1'b1;
            commits[0].cause = {1'b1, 23'b0, interrupt_cause};
            trap.valid = 1'b1;
            trap.interrupt = 1'b1;
            trap.cause = interrupt_cause;
            trap.pc = arch_pc;
            trap.tval = '0;
        end
        commit_branch_bank = first_bank ^ decision.branches[!first_bank];
        commit_branch_valid = |decision.branches;
    end

    assign stream_change_now = interrupt_take || wake_take || decision.changes_stream;
    assign next_stream = stream + stream_t'(stream_change_now);
    assign flush_units = stream_change_now;

    assign memory_commit = decision.memory_commit;
    assign memory_discard = decision.memory_discard;

    // commit_bus carries a committing load's value to the operands still
    // waiting on it; every reader takes tag and value only with valid.
    always_comb begin
        commit_bus.valid = decision.load_retires;
        commit_bus.tag = memory_immediate.valid ? memory_head.tag : memory_response.tag;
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
        logic [FU_COUNT-1:0] complete;

        complete = '0;
        complete_after[0] = '0;
        for (int n = 0; n < LANES; n++) begin
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                complete[unit] = complete[unit] || front_lane[unit][n];
            end
            complete_after[n + 1] = complete;
            barrier_lane[n] = barrier_valid && lane_tag[n] == barrier_tag;
        end
        for (int n = 0; n <= LANES; n++) begin
            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                room_after[n][j] = n > j || count < COUNT_W'(DEPTH + n - j);
            end
        end
    end

    always_comb begin
        for (int unit = 0; unit < FU_COUNT; unit++) begin
            logic [LANES-1:0] completes;

            for (int k = 0; k < LANES; k++) begin
                completes[k] = front_lane[unit][k];
            end
            unit_complete[unit] = |(decision.leaves & completes) || (unit == FU_MEM_INDEX && early_issue);
        end
        barrier_popped = |(decision.leaves & barrier_lane);
    end

    always_comb begin
        for (int port = 0; port < COMMIT_LIMIT; port++) begin
            registers_if.write_enable[port] = commits[port].valid && !commits[port].trap &&
                commits[port].write_rd && commits[port].rd != '0;
            registers_if.write_address[port] = commits[port].rd;
            registers_if.write_data[port] = commits[port].rd_value;
        end
    end

    // Input buffer. A stream change empties it, and decode sends what is left
    // of older streams before the first micro-op of the current one, so every
    // group behind a current-stream micro-op holds another.
    logic input_flush; // discard every buffered group this cycle
    logic group_in_present;
    logic [WIDTH-1:0] group_in_current;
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
        logic [UPCOMING-1:0] stored_micro_ops; // one-hot or zero: the number of valid bits in buffered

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

    // The candidates' micro-ops, each read once in the bank of its tag: bank
    // holds candidate 0 when the parity of tail is bank, else candidate 1. One
    // RAM per input lane keeps the stored groups; a candidate of the arriving
    // group bypasses it.
    uop_t [BANKS-1:0][WIDTH-1:0] stored_uop;
    uop_t [BANKS-1:0] bank_uop;
    uop_t [ISSUE_LIMIT-1:0] candidate; // the same micro-ops in program order

    for (genvar lane_index = 0; lane_index < WIDTH; lane_index++) begin : input_lanes
        buffer_row_t [BANKS-1:0] read_row;
        uop_t [BANKS-1:0] read_uop;

        for (genvar bank = 0; bank < BANKS; bank++) begin : reads
            assign read_row[bank] = stored_slot[bank].row;
            assign stored_uop[bank][lane_index] = read_uop[bank];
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
    end

    always_comb begin
        for (int bank = 0; bank < BANKS; bank++) begin
            logic arriving_lane;

            arriving_lane = 1'b0;
            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                if (issue_tag[j][0] == 1'(bank)) begin
                    arriving_lane = upcoming[j].lane;
                end
            end
            if (stored_slot[bank].valid) begin
                bank_uop[bank] = stored_uop[bank][stored_slot[bank].lane && WIDTH > 1];
            end
            else begin
                bank_uop[bank] = group_in[arriving_lane && WIDTH > 1];
            end
        end
    end

    for (genvar j = 0; j < ISSUE_LIMIT; j++) begin : program_order
        assign candidate[j] = bank_uop[issue_tag[j][0]];
    end

    // Scoreboard queries for the candidates; can_issue[j] assumes every
    // earlier candidate issues, which holds whenever candidate j issues.
    logic [ISSUE_LIMIT-1:0][1:0] query_read;
    regidx_t [ISSUE_LIMIT-1:0][1:0] query_source;
    latency_t [ISSUE_LIMIT-1:0] query_relative_lat;
    logic [ISSUE_LIMIT-1:0] query_writes;
    regidx_t [ISSUE_LIMIT-1:0] query_rd;
    latency_t [ISSUE_LIMIT-1:0] query_return_lat;
    logic [ISSUE_LIMIT-1:0] query_unpredictable;
    logic [LANES:0][ISSUE_LIMIT-1:0] scoreboard_ready; // [n]: when lanes 0..n-1 pop
    logic [ISSUE_LIMIT-1:0][1:0] source_pending;
    logic [ISSUE_LIMIT-1:0][1:0] source_live;
    logic [ISSUE_LIMIT-1:0][1:0] source_same_cycle;
    tag_t [ISSUE_LIMIT-1:0][1:0] source_writer;
    logic [ISSUE_LIMIT-1:0] issued;

    always_comb begin
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            query_read[j][0] = candidate[j].read_rs1;
            query_read[j][1] = candidate[j].read_rs2;
            query_source[j][0] = candidate[j].rs1;
            query_source[j][1] = candidate[j].rs2;
            query_relative_lat[j] = latency_t'(fu_src_lat(candidate[j].fu_class));
            query_writes[j] = candidate[j].write_rd && !candidate[j].any_unit;
            query_rd[j] = candidate[j].rd;
            query_return_lat[j] = candidate[j].no_cost ? '0 : latency_t'(fu_return_lat(candidate[j].fu_class));
            query_unpredictable[j] = memory_kind(candidate[j].kind) && MEM_EXTRA_ASSUMED_LAT == 0;
        end
    end

    scoreboard #(
        .CLEAR_LANES(LANES),
        .ISSUE_LANES(ISSUE_LIMIT)
    ) timing_scoreboard (
        .clk(clk),
        .n_rst(n_rst),
        .flush(stream_change_now),
        .head(head),
        .leaves(decision.leaves),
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
        .source_pending(source_pending),
        .source_live(source_live),
        .source_same_cycle(source_same_cycle),
        .source_writer(source_writer)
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

    logic issue_enabled; // whatever commit does
    issue_facts_t [ISSUE_LIMIT-1:0] facts;
    issue_plan_t [LANES:0] plan_after;
    issue_plan_t plan; // all zero in a cycle that changes stream

    assign issue_enabled = !(interrupt_take || wake_take || flush_pending || halted);

    always_comb begin
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            facts[j].exists = upcoming[j].valid;
            facts[j].bank = issue_tag[j][0];
            facts[j].no_cost = candidate[j].no_cost;
            facts[j].untimed = candidate[j].no_cost || candidate[j].any_unit;
            facts[j].memory = memory_kind(candidate[j].kind);
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                facts[j].capable[unit] = (candidate[j].any_unit || fu_class_of(unit) == candidate[j].fu_class) &&
                    unit_insert_ready[unit];
            end
        end
    end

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
        taken = '0;
        memory_issued = '0;
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            logic [FU_COUNT-1:0] open; // units candidate j may take

            open = candidates[j].capable & free & ~taken;
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                logic [FU_COUNT-1:0] lower; // open units before this one

                for (int other = 0; other < FU_COUNT; other++) begin
                    lower[other] = other < unit && open[other];
                end
                result.takes[j][unit] = (open[unit] && !candidates[j].no_cost) && !(|lower);
            end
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

    // Whether the memory unit's front leaves is known last among the units, so
    // the picks are made for both answers.
    always_comb begin
        for (int n = 0; n <= LANES; n++) begin
            logic [FU_COUNT-1:0] free;
            issue_picks_t front_stays;
            issue_picks_t front_leaves;

            for (int unit = 0; unit < FU_COUNT; unit++) begin
                free[unit] = !unit_stalled[unit] || complete_after[n][unit];
            end
            front_stays = pick_units(issue_enabled, free, room_after[n], facts);
            free[FU_MEM_INDEX] = 1'b1;
            front_leaves = pick_units(issue_enabled, free, room_after[n], facts);
            plan_after[n] = plan_issue(early_after[n] ? front_leaves : front_stays, scoreboard_ready[n], facts);
        end
    end

    // Bit by bit, so the select is one AND-OR over the popped counts.
    always_comb begin
        for (int index = 0; index < $bits(issue_plan_t); index++) begin
            logic [LANES:0] choices;

            for (int n = 0; n <= LANES; n++) begin
                choices[n] = plan_after[n][index];
            end
            plan[index] = |(decision.issues & choices);
        end
    end

    // Where issue ends decides the input buffer's next head.
    buffer_row_t next_stored_head; // meaningful unless the cycle changes stream
    logic group_leaves;

    always_comb begin
        buffer_row_t [ISSUE_LIMIT-1:0] head_at; // next_stored_head when issue ends at candidate j
        buffer_row_t [ISSUE_LIMIT-1:0] head_after; // when it ends after candidate j
        logic [ISSUE_LIMIT-1:0] leaves_at; // a group has left by then
        logic [ISSUE_LIMIT-1:0] leaves_after;

        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            head_at[j] = upcoming[j].valid ? upcoming[j].row : tail_after;
            head_after[j] = upcoming[j].row + buffer_row_t'(upcoming[j].lane == 1'(WIDTH - 1));
        end
        if (!issue_enabled) begin
            head_at[0] = stored_head;
        end
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            leaves_at[j] = head_at[j] != stored_head;
            leaves_after[j] = head_after[j] != stored_head;
        end
        group_leaves = |{plan.ends_at & leaves_at, plan.ends_after & leaves_after};
        for (int index = 0; index < BUFFER_INDEX_W; index++) begin
            logic [ISSUE_LIMIT-1:0] bits_at;
            logic [ISSUE_LIMIT-1:0] bits_after;

            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                bits_at[j] = head_at[j][index];
                bits_after[j] = head_after[j][index];
            end
            next_stored_head[index] = |{plan.ends_at & bits_at, plan.ends_after & bits_after};
        end
    end

    assign issued = plan.issues;
    // With the buffer full, one group has to leave to make room.
    assign can_reserve = input_flush || !buffer_full || group_leaves;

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

    always_comb begin
        for (int bank = 0; bank < BANKS; bank++) begin
            for (int source = 0; source < 2; source++) begin
                logic reads;
                tag_t writer;
                fu_index_t writer_unit; // of a writer issued in an earlier cycle
                word_t [FU_CODES-1:0] computed; // the writer's result if the unit computes it
                logic done;
                logic arrives; // the writer's result is on a bus; whether the commit bus carries one settles last

                reads = source == 0 ? bank_uop[bank].read_rs1 : bank_uop[bank].read_rs2;
                writer = operand_writer[bank][source];
                writer_unit = unit_read[writer[0]][bank][source];
                done = entry_done[writer];
                for (int code = 0; code < FU_CODES; code++) begin
                    if (code < BUS_COUNT) begin
                        computed[code] = done ? result_read[bank][source][code] : buses[code].value;
                    end
                    else begin
                        computed[code] = computed[BUS_COUNT - 1];
                    end
                end
                arrives = bus_delivers(settled_buses, writer_unit, writer) || (commit_bus.valid &&
                    (writer_unit == fu_index_t'(FU_MEM_INDEX) && !memory_result.valid && commit_bus.tag == writer));
                bank_operands[bank][source].tag = writer;
                // An earlier candidate of this cycle has no result yet, and what
                // its tag reads of the per-entry state is not its own.
                if (operand_same_cycle[bank][source]) begin
                    bank_operands[bank][source].unit = issue_unit[writer[0]];
                end
                else begin
                    bank_operands[bank][source].unit = writer_unit;
                end
                bank_operands[bank][source].ready = !reads || !operand_live[bank][source] ||
                    (!operand_same_cycle[bank][source] && (done || arrives));
                if (operand_live[bank][source]) begin
                    bank_operands[bank][source].value = computed[writer_unit];
                end
                else begin
                    bank_operands[bank][source].value = registers_if.read_data[2 * bank + source];
                end
            end
        end
    end

    // At most one access enters the memory unit per cycle, and issue is in
    // order, so it is the first candidate that is a load or store. Its operands
    // therefore reach the address adder without waiting for the issue decision.
    logic access_bank;

    assign access_bank = tail[0] ^ !memory_kind(bank_uop[tail[0]].kind);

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
            logic [WAIT_ON-1:0] younger; // pending ones younger than a

            for (int b = 0; b < WAIT_ON; b++) begin
                younger[b] = pending[b] && tag_offset(pending_tag[b], head) > tag_offset(pending_tag[a], head);
            end
            if (pending[a] && younger == '0) begin
                access_wait_tag = access_wait_tag | pending_tag[a];
            end
        end
    end

    // Unit pushes: the token pipeline of every unit a candidate takes, and the
    // datapath (operand queue) of the unit that computes the micro-op. A
    // unit's payload and operands are meaningful only with its push, so they
    // come from bank 1 unless bank 0 pushes.
    always_comb begin
        for (int unit = 0; unit < FU_COUNT; unit++) begin
            logic [BANKS-1:0] computes; // the unit computes the bank's micro-op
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
            from = !plan.enters[0][unit];
            uop = bank_uop[from];
            unit_push[unit] = plan.enters[0][unit] || plan.enters[1][unit];
            unit_push_tag[unit] = bank_tag[from];
            datapath_push[unit] = (plan.enters[0][unit] && computes[0]) || (plan.enters[1][unit] && computes[1]);
            operands_from = unit == FU_MEM_INDEX ? access_bank : from;
            datapath_operands[unit] = bank_operands[operands_from];
            int_payload[unit] = '{
                tag: bank_tag[from],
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
                tag: bank_tag[from],
                op: uop.mul_op
            };
            div_payload[unit] = '{
                tag: bank_tag[from],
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
    } queue_front_t;

    queue_front_t [LANES:0] front_after;
    queue_front_t next_front;
    logic [COUNT_W-1:0] next_count;

    always_comb begin
        for (int n = 0; n <= LANES; n++) begin
            front_after[n].head = head + tag_t'(n);
            for (int i = 0; i <= ISSUE_LIMIT; i++) begin
                front_after[n].count[i] = count + COUNT_W'(i - n);
            end
            if (wrong_count > COUNT_W'(n)) begin
                front_after[n].wrong_count = wrong_count - COUNT_W'(n);
                front_after[n].current_tag = current_tag;
            end
            else begin
                front_after[n].wrong_count = '0;
                front_after[n].current_tag = head + tag_t'(n);
            end
        end
        for (int index = 0; index < $bits(queue_front_t); index++) begin
            logic [LANES:0] choices;

            for (int n = 0; n <= LANES; n++) begin
                choices[n] = front_after[n][index];
            end
            next_front[index] = |(decision.popped & choices);
        end
        next_count = '0;
        for (int i = 0; i <= ISSUE_LIMIT; i++) begin
            if (issue_count[i]) begin
                next_count = next_count | next_front.count[i];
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
        end
        else begin
            head <= next_front.head;
            count <= next_count;
            if (stream_change_now) begin
                wrong_count <= next_front.count[0];
                current_tag <= tail;
            end
            else begin
                wrong_count <= next_front.wrong_count;
                current_tag <= next_front.current_tag;
            end
            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                if (issued[j]) begin
                    tail <= tail + tag_t'(j + 1);
                end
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

    always_comb begin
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
                next_slot[bank][index] = |{plan.ends_at & behind[ISSUE_LIMIT-1:0],
                    plan.ends_after & behind[ISSUE_LIMIT:1]};
            end
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            stored_head <= '0;
            stored_tail <= '0;
            stored_slot <= '0;
        end
        else if (input_flush) begin
            stored_head <= '0;
            stored_tail <= '0;
            stored_slot <= '0;
        end
        else begin
            stored_head <= next_stored_head;
            stored_tail <= tail_after;
            stored_slot <= next_slot;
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

                writer = operand_writer[bank][source];
                if (n_rst && bank_issued[bank] && operand_live[bank][source] && !operand_same_cycle[bank][source] &&
                        entry_done[writer] &&
                        !result_written[unit_read[writer[0]][bank][source]][writer]) begin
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

    always @(posedge clk or negedge n_rst) begin
        for (int outcome = 0; outcome < OUTCOMES; outcome++) begin
            if (n_rst && memory_immediate.valid == (outcome != OUTCOME_NONE) &&
                    (early_chain.early != request_choices[outcome].early ||
                    early_chain.early != final_choices[outcome].early)) begin
                $fatal(1, "execute: commit chains disagree on the early memory issue");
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
                if (n_rst && early_chain.early[iteration] && holds) begin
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
            if (n_rst && decision.commits[bank] && !decision.traps[bank] && record_entry[bank].kind == KIND_CSR &&
                    record_entry[bank].write_rd && !record_entry[bank].serialize_after) begin
                $fatal(1, "execute: a CSR micro-op without serialize_after has no path to its consumers");
            end
        end
    end
`endif
endmodule
`endif // EXECUTE_SV
