`ifndef FETCH2
`define FETCH2
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "pipeline_pkg.vh"
`include "frontend_pkg.vh"
`include "branch_predictor.sv"

// gem5 Fetch2 (src/cpu/minor/fetch2.cc) with gem5's RISC-V parcel decoder
// (src/arch/riscv/decoder.cc). The input buffer holds FETCH2_INPUT_BUFFER
// lines; fetch1's registered line_in is its tail, so a line can be used in
// the cycle it arrives. Fetch1 reserves a slot when it requests a line;
// can_reserve tells fetch1 whether a slot is free after this cycle's pops.
//
// Each cycle, in gem5's order:
// 1. The predictor applies execute's outcome (branch_predictor).
// 2. A stream-changing execute branch empties the buffer and forgets the PC.
// 3. A line that arrives in the cycle after a taken prediction is dropped,
//    also while decode cannot take a group.
// 4. Unless decode_can_reserve is low, extract up to DECODE_WIDTH
//    instructions across buffered lines. A line is read one aligned word at
//    a time; a 32-bit instruction starting in a word's upper half takes the
//    lower half of the next word, in the same cycle when that word is
//    available. A line is popped once its last word is used. Every control
//    instruction and ECALL is predicted; a taken prediction ends the group,
//    empties the buffer and advances the prediction number.
//    A faulting line yields one fault instruction and empties the buffer.
// 5. A non-empty group is registered for decode (group_out) and takes a
//    slot in decode's input buffer (decode_reserve).
//
// Line bookkeeping follows gem5: the first line of a run sets the PC and
// resets the parcel decoder; later lines continue at the held PC. A run ends
// with a stream change, a taken prediction or a fault. A taken prediction
// ends the run here on the edge that registers prediction_out; fetch1 acts on
// prediction_out one cycle later and can deliver one more line of the old run
// in between. That line is the only one in the list. Fetch1 discards every
// later response of the old run, so the line beside a valid prediction_out is
// the one gem5 drops for its older prediction number. The number itself wraps
// and takes no part in the choice (pipeline_pkg). Fetch1 requests a run's
// lines at consecutive addresses, so the buffered lines, a line_in that step 3
// keeps and the held PC belong to one run: a buffered line needs no address,
// stream or prediction of its own. A fault instruction carries the
// address of its faulting parcel in the instruction field: the line address
// when the instruction's first half came from the previous line, otherwise
// its PC.
//
// The extraction reads a window of halfword parcels: the first half of a
// straddling instruction the decoder holds, then the parcels of the two
// oldest lines. Each lane starts where the previous one ends, found from the
// length bits of the parcels alone; the instructions are selected afterwards.
// Extraction and predictions come from registers; decode_can_reserve selects
// between the cycle's two outcomes.
//
// n_rst is asynchronous and active low; it empties the buffer, the
// reservations and the outputs, and the next valid line starts a run.
module fetch2 #(
    parameter bit DIRECT_EXEC_RESERVE = 1'b0
) (
    input  logic clk,
    input  logic n_rst,
    input  pipeline_pkg::fetch_line_t line_in, // fetch1's registered line
    input  pipeline_pkg::branch_t execute_branch, // after BRANCH_DELAY registers
    input  logic decode_can_reserve, // late: decode's buffer has a free slot after its pops
    input  logic fetch1_reserve, // fetch1 requested a line this cycle
    input  logic fetch1_discard, // fetch1 dropped a stale response this cycle
    input  logic exec_can_reserve,
    input  logic decode_can_reserve_if_exec,
    input  logic decode_can_reserve_if_held,
    input  logic fetch1_reserve_if_exec,
    input  logic fetch1_reserve_if_held,
    output logic can_reserve, // for fetch1: a slot is free after this cycle's pops
    output logic can_reserve_if_decode, // precomputed can_reserve when decode_can_reserve is high
    output logic can_reserve_if_held, // precomputed can_reserve when decode_can_reserve is low
    output logic decode_reserve, // a group is sent this cycle
    output pipeline_pkg::fetched_group_t group_out, // registered; a lane holds in the one cycle its valid is high
    output pipeline_pkg::branch_t prediction_out // registered; meaningful when reason is not BRANCH_NONE
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import frontend_pkg::*;

    localparam int CAPACITY = FETCH2_INPUT_BUFFER;
    localparam int LANES = DECODE_WIDTH;
    localparam int LINE_PARCELS = FETCH1_LINE_BYTES / 2;
    localparam int OFFSET_W = $clog2(FETCH1_LINE_BYTES);
    localparam int COUNT_W = $clog2(CAPACITY + 1);
    localparam int LANE_INDEX_W = LANES > 1 ? $clog2(LANES) : 1;
    localparam int LIST = CAPACITY > 2 ? CAPACITY : 2;
    // Window positions: 0 is the held half, then the parcels of two lines.
    localparam int POSITIONS = 1 + 2 * LINE_PARCELS;
    localparam int LINE0_LAST = LINE_PARCELS;
    localparam int LINE1_FIRST = LINE_PARCELS + 1;

    if (LANES < 1 || LANES > 2) begin : invalid_width
        $fatal(1, "DECODE_WIDTH (%0d) must be 1 or 2", LANES);
    end
    // An illegal width generates no lane, so the check above is the first message.
    localparam int BUILT_LANES = in_range(LANES, 1, 2) ? LANES : 0;
    if (!in_range(CAPACITY, 1, COUNT_MOST)) begin : invalid_capacity
        $fatal(1, "FETCH2_INPUT_BUFFER (%0d) must be from 1 to %0d", CAPACITY, COUNT_MOST);
    end
    // Two lanes cover four parcels, so a group never uses up the second line.
    if (FETCH1_LINE_BYTES != 8) begin : invalid_line
        $fatal(1, "FETCH1_LINE_BYTES (%0d) must be 8", FETCH1_LINE_BYTES);
    end

    typedef logic [COUNT_W-1:0] count_t;

    typedef struct packed {
        logic access_fault;
        logic [LINE_BITS-1:0] data;
    } line_t;

    line_t [CAPACITY-1:0] buffer; // the run's lines in age order, buffer[0] the head
    count_t buffer_count;
    count_t used; // reserved slots plus buffered lines, the tail included
    (* max_fanout = 24 *) logic have_pc; // a run is open; high while a line is buffered
    word_t pc; // next instruction of the open run
    logic [31:OFFSET_W] pc_next_line_r; // registered pc[31:OFFSET_W] + 1'b1 for second_line_address
    logic mid; // the decoder holds the first half of the 32-bit instruction at pc; low without have_pc
    logic [15:0] mid_parcel;
    stream_t stream; // of the open run
    prediction_t prediction_number; // gem5 predictionSeqNum, modulo 2**PREDICTION_W

    // The input list: buffered lines, then the tail.
    line_t [LIST-1:0] list; // entries at and above list_count are meaningless
    count_t list_count;

    always_comb begin : input_list
        list = '0;
        for (int index = 0; index < CAPACITY; index++) begin
            list[index] = buffer[index];
            if (count_t'(index) == buffer_count) begin
                list[index] = '{access_fault: line_in.access_fault, data: line_in.data};
            end
        end
        list_count = buffer_count + count_t'(line_in.valid);
    end

    // Steps 2 and 3: a stream change empties the list, and so does the cycle
    // after a taken prediction, when the list holds at most a line of the run
    // that the prediction ended. One cycle is enough because fetch1's line_out
    // is the only register on the way to line_in, prediction_out is the only
    // one on the way back to fetch1, and both stages see each execute_branch in
    // the same cycle: a register added to either path must lengthen the flush
    // by a cycle.
    logic flush;

    assign flush = branch_changes_stream(execute_branch.reason) || prediction_out.reason == BRANCH_PREDICTION;

    (* max_fanout = 24 *) word_t start_pc;
    stream_t start_stream;
    logic [1:0] line_present;

    assign start_pc = have_pc ? pc : line_in.pc;
    assign start_stream = have_pc ? stream : line_in.stream;
    assign line_present[0] = !flush && list_count != '0;
    assign line_present[1] = !flush && int'(list_count) >= 2;

    // Step 4 without predictions. at[lane] is the one-hot window position of
    // the lane's first parcel; at[LANES] is where the next group starts.
    logic [POSITIONS-1:0][15:0] parcels;
    logic [POSITIONS-1:0] long_parcel; // an instruction starting here has 32 bits
    logic [LANES:0][POSITIONS-1:0] at;
    logic [LANES:0] in_line1;
    logic [LANES-1:0] straddle; // starts in line 0 and ends in line 1
    logic [LANES:0] live; // every earlier lane is an instruction without a fault
    logic [LANES-1:0] lane_valid;
    logic [LANES-1:0] lane_fault;
    logic [LANES-1:0] lane_long;
    word_t [LANES-1:0] lane_instruction;
    word_t [LANES:0] lane_pc; // lane_pc[lane + 1] is the lane's fall-through address
    word_t second_line_address; // of the line after the one that holds start_pc

    always_comb begin : window
        parcels[0] = mid_parcel;
        long_parcel[0] = 1'b1;
        for (int parcel = 0; parcel < LINE_PARCELS; parcel++) begin
            parcels[1 + parcel] = list[0].data[16 * parcel +: 16];
            parcels[LINE1_FIRST + parcel] = list[1].data[16 * parcel +: 16];
        end
        for (int position = 1; position < POSITIONS; position++) begin
            long_parcel[position] = !is_compressed(parcels[position]);
        end
    end

    always_comb begin : positions
        at = '0;
        at[0][0] = mid;
        for (int parcel = 0; parcel < LINE_PARCELS; parcel++) begin
            at[0][1 + parcel] = !mid && start_pc[OFFSET_W-1:1] == (OFFSET_W-1)'(parcel);
        end
        for (int lane = 0; lane < LANES; lane++) begin
            for (int position = 1; position < POSITIONS; position++) begin
                at[lane + 1][position] = at[lane][position - 1] && !long_parcel[position - 1];
                if (position > 1) begin
                    at[lane + 1][position] = at[lane + 1][position] ||
                        (at[lane][position - 2] && long_parcel[position - 2]);
                end
            end
        end
    end

    // The data of a faulting line is meaningless: a fault in line 0 decides
    // lane 0 without its length bits.
    always_comb begin : lane_state
        live = '0;
        live[0] = line_present[0];
        for (int lane = 0; lane <= LANES; lane++) begin
            in_line1[lane] = |at[lane][POSITIONS-1:LINE1_FIRST];
        end
        for (int lane = 0; lane < LANES; lane++) begin
            straddle[lane] = !list[0].access_fault && at[lane][LINE0_LAST] && long_parcel[LINE0_LAST];
            lane_valid[lane] = live[lane] && ((!in_line1[lane] && !straddle[lane]) || line_present[1]);
            lane_fault[lane] = list[0].access_fault ||
                ((in_line1[lane] || straddle[lane]) && list[1].access_fault);
            live[lane + 1] = lane_valid[lane] && !lane_fault[lane];
        end
    end

    // Every address of the group lies in the line of start_pc or in the next
    // one. The held half is the last parcel before line 0, so after it every
    // position is in the next line. Registered pc_next_line_r keeps have_pc
    // off the 29-bit line-increment carry chain.
    always_comb begin : addresses
        logic [31:OFFSET_W] line_in_next_line;

        line_in_next_line = line_in.pc[31:OFFSET_W] + 1'b1;
        second_line_address = {have_pc ? pc_next_line_r : line_in_next_line, OFFSET_W'(0)};
        lane_pc[0] = start_pc;
        for (int lane = 1; lane <= LANES; lane++) begin
            lane_pc[lane] = mid || in_line1[lane] ? second_line_address : {start_pc[31:OFFSET_W], OFFSET_W'(0)};
            for (int position = 1; position < POSITIONS; position++) begin
                lane_pc[lane][OFFSET_W-1:1] = lane_pc[lane][OFFSET_W-1:1] |
                    ({(OFFSET_W-1){at[lane][position]}} & (OFFSET_W-1)'(position - 1));
            end
        end
    end

    // mtval of a fault: an instruction starting in the faulting line 0 gives
    // its PC; every other fault is at the start of the faulting line.
    always_comb begin : instructions
        for (int lane = 0; lane < LANES; lane++) begin
            lane_long[lane] = 1'b0;
            lane_instruction[lane] = '0;
            for (int position = 0; position < POSITIONS - 1; position++) begin
                lane_long[lane] = lane_long[lane] || (at[lane][position] && long_parcel[position]);
                lane_instruction[lane] = lane_instruction[lane] | ({32{at[lane][position]}} &
                    {parcels[position + 1] & {16{long_parcel[position]}}, parcels[position]});
            end
            if (lane_fault[lane]) begin
                lane_instruction[lane] = list[0].access_fault && !mid ? start_pc : second_line_address;
            end
        end
    end

    // Predictions for the extracted lanes.
    logic [LANES-1:0] lookup_valid;
    control_flags_t [LANES-1:0] lookup_flags;
    (* max_fanout = 16 *) logic [LANES-1:0] predict_taken;
    word_t [LANES-1:0] predict_target;
    predictor_id_t [LANES-1:0] predict_id;
    logic [LANES-1:0] allocate_if_sent;
    logic send;

    for (genvar lane = 0; lane < BUILT_LANES; lane++) begin : lookups
        assign lookup_flags[lane] = control_flags(lane_instruction[lane]);
        assign lookup_valid[lane] = lane_valid[lane] && !lane_fault[lane] && lookup_flags[lane].predicted;
    end

    branch_predictor #(
        .RECORDS(32),
        .COMMIT_WINDOW(4),
        .BANKED_BTB(1'b1),
        .CONSECUTIVE_LANES(OFFSET_W == 3)
    ) predictor(
        .clk(clk),
        .n_rst(n_rst),
        .lookup_valid(lookup_valid),
        .lookup_pc(lane_pc[LANES-1:0]),
        .lookup_fall_through(lane_pc[LANES:1]),
        .lookup_flags(lookup_flags),
        .predict_taken(predict_taken),
        .predict_target(predict_target),
        .predict_id(predict_id),
        .allocate_if_sent(allocate_if_sent),
        .allocate_enable(decode_can_reserve),
        .outcome(execute_branch),
        .lookup_line0(start_pc),
        .lookup_line1(second_line_address)
    );

    // The first taken lane ends the group.
    logic taken;
    logic [LANE_INDEX_W-1:0] taken_lane;
    logic [LANES-1:0] delivered; // lanes in the group when it is sent

    always_comb begin : first_taken
        taken = 1'b0;
        taken_lane = '0;
        for (int lane = 0; lane < LANES; lane++) begin
            delivered[lane] = lane_valid[lane] && !taken;
            if (!taken && predict_taken[lane]) begin
                taken = 1'b1;
                taken_lane = LANE_INDEX_W'(lane);
            end
        end
    end

    always_comb begin : make_allocate_if_sent
        allocate_if_sent[0] = lookup_valid[0];
        if (LANES > 1) begin
            allocate_if_sent[1] = lookup_valid[1] && !predict_taken[0];
        end
    end
    assign send = decode_can_reserve && delivered[0];
    assign decode_reserve = send;

    // decode_can_reserve arrives late in the cycle: it selects between the
    // held outcome (decode blocked), which keeps or empties the list, and the
    // run outcome, which also pops line 0 once an extracted instruction ends
    // past it or its last parcel is saved as a first half. The data of an
    // absent or faulting line is undefined, so only lanes that hold an
    // instruction without a fault take part. taken comes from the predictor
    // lookups and selects last in the run.
    logic ends_without_taken; // the run outcome empties the list whatever the predictor answers
    logic run_ends;
    logic pop; // line 0 is used up
    logic holds_half; // line 0 ends with the first half of an instruction
    word_t run_pc;
    logic run_mid;

    always_comb begin : run_outcome
        ends_without_taken = flush;
        run_pc = lane_pc[0];
        holds_half = 1'b0;
        pop = 1'b0;
        for (int lane = 0; lane < LANES; lane++) begin
            ends_without_taken = ends_without_taken || (lane_valid[lane] && lane_fault[lane]);
            if (lane_valid[lane]) begin
                run_pc = lane_pc[lane + 1];
            end
            holds_half = holds_half || (live[lane] && straddle[lane] && !line_present[1]);
            pop = pop || (live[lane + 1] && in_line1[lane + 1]);
        end
        pop = pop || holds_half;
        run_mid = line_present[0] ? holds_half : mid;
        run_ends = taken || ends_without_taken;
    end

    // used for each number of lines popped, after this cycle's discard.
    count_t used_after_none;
    count_t used_after_one;
    count_t used_after_all;
    logic free_after_none; // a slot is free after no pop; one pop always frees one
    logic free_after_all;
    logic can_reserve_run;
    logic can_reserve_held;

    assign used_after_none = used - count_t'(fetch1_discard);
    assign used_after_one = used - 1'b1 - count_t'(fetch1_discard);
    assign used_after_all = used - list_count - count_t'(fetch1_discard);
    assign free_after_none = used < count_t'(CAPACITY);
    assign free_after_all = used - list_count < count_t'(CAPACITY);
    assign can_reserve_run = run_ends ? free_after_all : pop || free_after_none;
    assign can_reserve_held = flush ? free_after_all : free_after_none;
    assign can_reserve_if_decode = can_reserve_run;
    assign can_reserve_if_held = can_reserve_held;
    assign can_reserve = decode_can_reserve ? can_reserve_run : can_reserve_held;

    // A select written as AND-OR. Synthesis rewrites a ternary between two
    // sums as one sum of a selected operand, which puts the adder behind a
    // late select bit; this form keeps the sums ahead of it.
    function automatic count_t pick(input logic select, input count_t when_high, input count_t when_low);
        return ({COUNT_W{select}} & when_high) | ({COUNT_W{!select}} & when_low);
    endfunction

    // The occupancy for one value of (dec_res, f1_res).
    function automatic count_t next_used_for(
        input logic dec_res,
        input logic f1_res,
        input count_t none,
        input count_t one,
        input count_t all
    );
        count_t base;

        base = pick(dec_res, pick(run_ends, all, pick(pop, one, none)), pick(flush, all, none));
        return f1_res ? base + 1'b1 : base;
    endfunction

    // The occupancy for one value of fetch1_reserve.
    function automatic count_t next_used(input count_t none, input count_t one, input count_t all);
        return pick(decode_can_reserve, pick(run_ends, all, pick(pop, one, none)), pick(flush, all, none));
    endfunction

    logic shift; // line 0 leaves and the others move up
    count_t used_if_exec;
    count_t used_if_held;
    count_t count_if_run;
    count_t count_if_hold;
    count_t count_if_exec;
    count_t count_if_held;
    logic shift_if_exec;
    logic shift_if_held;

    assign shift = decode_can_reserve && pop;
    assign shift_if_exec = decode_can_reserve_if_exec && pop;
    assign shift_if_held = decode_can_reserve_if_held && pop;
    assign count_if_run = run_ends ? '0 : (pop ? list_count - 1'b1 : list_count);
    assign count_if_hold = flush ? '0 : list_count;
    assign count_if_exec = decode_can_reserve_if_exec ? count_if_run : count_if_hold;
    assign count_if_held = decode_can_reserve_if_held ? count_if_run : count_if_hold;

    // next_used_for reads run_ends, pop and flush directly. always_comb is
    // sensitive to them; an assign is sensitive only to the call's arguments.
    always_comb begin : occupancy
        used_if_exec = next_used_for(decode_can_reserve_if_exec, fetch1_reserve_if_exec,
            used_after_none, used_after_one, used_after_all);
        used_if_held = next_used_for(decode_can_reserve_if_held, fetch1_reserve_if_held,
            used_after_none, used_after_one, used_after_all);
    end

    always_ff @(posedge clk, negedge n_rst) begin : buffer_state
        if (!n_rst) begin
            buffer <= '0;
            buffer_count <= '0;
            used <= '0;
        end
        else begin
            if (DIRECT_EXEC_RESERVE) begin
                for (int index = 0; index < CAPACITY; index++) begin
                    line_t next_if_exec;
                    line_t next_if_held;

                    next_if_exec = shift_if_exec ? list[index + 1 < LIST ? index + 1 : index] : list[index];
                    next_if_held = shift_if_held ? list[index + 1 < LIST ? index + 1 : index] : list[index];
                    buffer[index] <= exec_can_reserve ? next_if_exec : next_if_held;
                end
                buffer_count <= exec_can_reserve ? count_if_exec : count_if_held;
                used <= exec_can_reserve ? used_if_exec : used_if_held;
            end
            else begin
                for (int index = 0; index < CAPACITY; index++) begin
                    buffer[index] <= shift ? list[index + 1 < LIST ? index + 1 : index] : list[index];
                end
                if (decode_can_reserve ? run_ends : flush) begin
                    buffer_count <= '0;
                end
                else begin
                    buffer_count <= shift ? list_count - 1'b1 : list_count;
                end
                // fetch1_reserve depends on can_reserve, so it selects last.
                used <= pick(fetch1_reserve,
                    next_used(used_after_none + 1'b1, used_after_one + 1'b1, used_after_all + 1'b1),
                    next_used(used_after_none, used_after_one, used_after_all));
            end
        end
    end

    logic have_pc_if_exec;
    logic have_pc_if_held;
    word_t pc_if_exec;
    word_t pc_if_held;
    logic mid_if_exec;
    logic mid_if_held;
    logic [15:0] mid_parcel_if_exec;
    logic [15:0] mid_parcel_if_held;
    logic pred_taken_if_exec;
    logic pred_taken_if_held;
    prediction_t pred_num_if_exec;
    prediction_t pred_num_if_held;
    logic [LANES-1:0] group_valid_if_exec;
    logic [LANES-1:0] group_valid_if_held;

    assign have_pc_if_exec = (have_pc || line_in.valid) && !(decode_can_reserve_if_exec ? run_ends : flush);
    assign have_pc_if_held = (have_pc || line_in.valid) && !(decode_can_reserve_if_held ? run_ends : flush);
    assign pc_if_exec = decode_can_reserve_if_exec ? run_pc : start_pc;
    assign pc_if_held = decode_can_reserve_if_held ? run_pc : start_pc;
    assign mid_if_exec = decode_can_reserve_if_exec ? (run_mid && !run_ends) : (mid && !flush);
    assign mid_if_held = decode_can_reserve_if_held ? (run_mid && !run_ends) : (mid && !flush);
    assign mid_parcel_if_exec = (holds_half && decode_can_reserve_if_exec) ? parcels[LINE0_LAST] : mid_parcel;
    assign mid_parcel_if_held = (holds_half && decode_can_reserve_if_held) ? parcels[LINE0_LAST] : mid_parcel;
    assign pred_taken_if_exec = decode_can_reserve_if_exec && taken;
    assign pred_taken_if_held = decode_can_reserve_if_held && taken;
    assign pred_num_if_exec = pred_taken_if_exec ? (prediction_number + 1'b1) : prediction_number;
    assign pred_num_if_held = pred_taken_if_held ? (prediction_number + 1'b1) : prediction_number;
    assign group_valid_if_exec = {LANES{decode_can_reserve_if_exec}} & delivered;
    assign group_valid_if_held = {LANES{decode_can_reserve_if_held}} & delivered;

    always_ff @(posedge clk, negedge n_rst) begin : run_state
        if (!n_rst) begin
            have_pc <= 1'b0;
            pc <= '0;
            pc_next_line_r <= 29'd1;
            mid <= 1'b0;
            mid_parcel <= '0;
            stream <= '0;
        end
        else begin
            word_t next_pc_val;

            if (DIRECT_EXEC_RESERVE) begin
                next_pc_val = exec_can_reserve ? pc_if_exec : pc_if_held;
                have_pc <= exec_can_reserve ? have_pc_if_exec : have_pc_if_held;
                pc <= next_pc_val;
                pc_next_line_r <= next_pc_val[31:OFFSET_W] + 1'b1;
                mid <= exec_can_reserve ? mid_if_exec : mid_if_held;
                mid_parcel <= exec_can_reserve ? mid_parcel_if_exec : mid_parcel_if_held;
            end
            else begin
                next_pc_val = decode_can_reserve ? run_pc : start_pc;
                have_pc <= (have_pc || line_in.valid) && !(decode_can_reserve ? run_ends : flush);
                pc <= next_pc_val;
                pc_next_line_r <= next_pc_val[31:OFFSET_W] + 1'b1;
                mid <= decode_can_reserve ? run_mid && !run_ends : mid && !flush;
                if (holds_half && decode_can_reserve) begin
                    mid_parcel <= parcels[LINE0_LAST];
                end
            end
            stream <= start_stream;
        end
    end

    always_ff @(posedge clk, negedge n_rst) begin : prediction_state
        if (!n_rst) begin
            prediction_number <= '0;
            prediction_out <= '0;
        end
        else begin
            logic take_pred;

            take_pred = DIRECT_EXEC_RESERVE ?
                (exec_can_reserve ? pred_taken_if_exec : pred_taken_if_held) :
                (decode_can_reserve && taken);
            prediction_out <= '0;
            prediction_out.reason <= take_pred ? BRANCH_PREDICTION : BRANCH_NONE;
            prediction_out.new_stream <= start_stream;
            prediction_out.new_prediction <= prediction_number + 1'b1;
            prediction_out.target <= predict_target[taken_lane];
            prediction_out.pc <= lane_pc[taken_lane];
            prediction_out.compressed <= !lane_long[taken_lane];
            prediction_out.taken <= 1'b1;
            if (DIRECT_EXEC_RESERVE) begin
                prediction_number <= exec_can_reserve ? pred_num_if_exec : pred_num_if_held;
            end
            else if (take_pred) begin
                prediction_number <= prediction_number + 1'b1;
            end
        end
    end

    always_ff @(posedge clk, negedge n_rst) begin : output_group
        if (!n_rst) begin
            group_out <= '0;
        end
        else begin
            for (int lane = 0; lane < LANES; lane++) begin
                group_out[lane].valid <= DIRECT_EXEC_RESERVE ?
                    (exec_can_reserve ? group_valid_if_exec[lane] : group_valid_if_held[lane]) :
                    (decode_can_reserve && delivered[lane]);
                group_out[lane].pc <= lane_pc[lane];
                group_out[lane].instruction <= lane_instruction[lane];
                group_out[lane].compressed <= !lane_long[lane] && !lane_fault[lane];
                group_out[lane].stream <= start_stream;
                group_out[lane].prediction <= prediction_number;
                group_out[lane].tried_predict <= lookup_valid[lane];
                group_out[lane].predicted_taken <= predict_taken[lane];
                group_out[lane].predicted_target <= predict_target[lane];
                group_out[lane].predictor_id <= predict_id[lane];
                group_out[lane].access_fault <= lane_fault[lane];
            end
        end
    end

`ifndef SYNTHESIS
    // Address of the line that continues the open run behind the buffered ones.
    word_t next_line_address;

    assign next_line_address = ((pc + (mid ? 32'd2 : 32'd0)) & ~word_t'(FETCH1_LINE_BYTES - 1)) +
        word_t'(buffer_count) * FETCH1_LINE_BYTES;

    logic predicted_in_stream; // a taken prediction came after the last stream change

    always_ff @(posedge clk, negedge n_rst) begin : stream_history
        if (!n_rst) begin
            predicted_in_stream <= 1'b0;
        end
        else if (branch_changes_stream(execute_branch.reason)) begin
            predicted_in_stream <= 1'b0;
        end
        else if (decode_can_reserve && taken) begin
            predicted_in_stream <= 1'b1;
        end
    end

    always @(posedge clk) begin : checks
        if (n_rst) begin
            assert (int'(used) <= CAPACITY && list_count <= used)
            else begin
                $error("fetch2: input buffer accounting broken (used %0d, lines %0d)", used, list_count);
            end
            assert (buffer_count == '0 || have_pc)
            else begin
                $error("fetch2: a line is buffered without an open run");
            end
            assert (!line_in.valid || flush || !have_pc ||
                (line_in.stream == stream && line_in.line_address == next_line_address))
            else begin
                $error("fetch2: line %h of stream %0d does not continue the open run at %h of stream %0d",
                    line_in.line_address, line_in.stream, next_line_address, stream);
            end
            assert (!line_in.valid || branch_changes_stream(execute_branch.reason) || !flush || buffer_count == '0)
            else begin
                $error("fetch2: a line of an older prediction arrived behind buffered lines");
            end
            assert (!line_in.valid || flush || !predicted_in_stream || line_in.prediction == prediction_number)
            else begin
                $error("fetch2: line %h of prediction %0d arrived in the run of prediction %0d",
                    line_in.line_address, line_in.prediction, prediction_number);
            end
        end
    end
`endif
endmodule
`endif // FETCH2
