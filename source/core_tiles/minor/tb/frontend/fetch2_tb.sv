`timescale 1ns/1ps
`include "pipeline_pkg.vh"
`include "frontend_pkg.vh"

// fetch2 alone (with its branch_predictor) against a cycle model of gem5's
// Fetch2::evaluate (src/cpu/minor/fetch2.cc:242-560) and the RISC-V decoder
// it drives on 4-byte machine words (src/arch/riscv/decoder.cc:64-114).
// Stubs:
//   - line source: fetch1's side of the contract (fetch1.cc:576-715) over the
//     program memory of frontend_program.svh: it reserves a fetch2 slot only
//     with can_reserve, keeps FETCH1_FETCH_LIMIT requests in flight with
//     lookup latencies from the case, follows prediction_out for its stream
//     and every stream-changing execute_branch, delivers line_in the cycle
//     after a response, raises fetch1_discard for a response whose request a
//     redirect followed and stops after a fault line until the next execute
//     redirect
//   - execute: directed cases queue stream changes; in random the stub
//     resolves group_out's control instructions of its current stream by
//     gem5 Execute's rules (CORRECT, UNPREDICTED, BAD_PREDICTION,
//     BAD_TARGET; conditional branches taken at random, jumps to their
//     encoded or a random target) 2-5 cycles later, and raises interrupts
//   - decode: decode_can_reserve always, never, or at random
// The bench observes fetch2 through its ports only. The model evaluates a
// cycle at the next edge, when fetch2's group for it is visible, and takes a
// control instruction's direction and target from its group_out lane: the
// predictor's answers are checked in branch_predictor_tb. A wrong conditional,
// call or return flag changes only those answers, so the model accepts it;
// case lookups compares the flags themselves. gem5's stream and prediction
// numbers never repeat: the model orders lines by the unbounded counts that
// the line source attaches (change, run), and expects the numbers on the ports
// truncated to STREAM_W and PREDICTION_W bits. The model requires
// tried_predict exactly on the instructions gem5 predicts (fetch2.cc:191-200,
// with the encodings of control_reference.svh) and ends the group at the first
// taken lane.
// For every cycle it requires can_reserve and decode_reserve, then the
// group_out of that cycle (every lane's valid; pc, instruction, compressed,
// stream, prediction, tried_predict, predicted_taken and access_fault of
// valid lanes) and prediction_out's reason, with its other fields when it is
// a prediction. Control instructions carry consecutive record ids,
// restarting after the record an outcome squashes (branch_predictor), so a
// group decode blocks takes no record. A fault instruction carries its mtval
// in instruction: the line address when the decoder held the instruction's
// first half, else its pc (fetched_instruction_t).
// Cases, each a named block with its own DUT and fixture:
//   extract (fetch2_tb_extract.svh): a line's instructions leave in the
//     cycle after it arrives, DECODE_WIDTH per group
//   straddle (fetch2_tb_straddle.svh): a 32-bit instruction whose second
//     half arrives four cycles after its first
//   credit (fetch2_tb_credit.svh): FETCH2_INPUT_BUFFER reservations fill the
//     buffer; can_reserve rises in the cycle a line is popped
//   prediction (fetch2_tb_prediction.svh): a trained jal ends its group and
//     redirects with the next prediction number; a line of the old
//     prediction is dropped while decode is blocked
//   fault (fetch2_tb_fault.svh): a fault in a straddling instruction's
//     second half and at a line start
//   stream (fetch2_tb_stream.svh): a stream change empties the buffer and the
//     new stream starts in a word's upper half
//   absent (fetch2_tb_absent.svh): the data of an absent or faulting line
//     changes no output and no state
//   lookups (fetch2_tb_lookups.svh): which encodings are looked up, the ones
//     that trap when executed included, and the flags of every parcel and of
//     every opcode, funct3 and upper 12 bits
//   wrap (fetch2_tb_wrap.svh): an instruction changes the stream after up to
//     2**PREDICTION_W + 1 taken predictions behind it, and the new stream's
//     first taken jump still drops the line behind it
//   random (fetch2_tb_random.svh): random programs, latencies, decode
//     backpressure, branch outcomes and interrupts
// The bench runs with the core's DECODE_WIDTH and FETCH2_INPUT_BUFFER.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch2_tb
module fetch2_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import frontend_pkg::*;

    localparam int LANES = DECODE_WIDTH;
    localparam int CAPACITY = FETCH2_INPUT_BUFFER;
    localparam int LIMIT = FETCH1_FETCH_LIMIT;
    localparam int SPACING = LIMIT > 1 ? 1 : 2; // cycles between lines at latency 0 while a buffer slot is free

    // Cycles from the arrival of a run's first line, in which starts
    // instructions start, to the arrival of its second one at latency 0. gem5's
    // Fetch1 requests a line in a cycle that begins with fewer than
    // FETCH1_FETCH_LIMIT requests in flight and leaves a slot of fetch2's buffer
    // unreserved after that cycle's pops (fetch1.cc:648-660); the line arrives
    // two cycles later. With two or more slots the limit alone spaces the first
    // two lines. A single slot is free again in the cycle in which fetch2 takes
    // the line's last instructions, LANES per cycle from its arrival on.
    function automatic int second_line_gap(input int starts);
        if (CAPACITY > 1) begin
            return SPACING;
        end
        return (starts + LANES - 1) / LANES + 1;
    endfunction

    // Each case has its own DUT and fixture. The cases run one after another,
    // and a fixture's clock runs only in its turn.
    localparam int CASES = 10;
    int turn; // position of the running case
    int failures; // failed cases

    for (genvar index = 0; index < CASES; index++) begin : cases
        localparam int TURN = index;

        logic clk;
        logic n_rst;
        fetch_line_t line_in;
        branch_t execute_branch;
        logic decode_can_reserve;
        logic fetch1_reserve;
        logic fetch1_discard;
        logic can_reserve;
        logic decode_reserve;
        fetched_group_t group_out;
        branch_t prediction_out;

        fetch2 dut(
            .clk(clk),
            .n_rst(n_rst),
            .line_in(line_in),
            .execute_branch(execute_branch),
            .decode_can_reserve(decode_can_reserve),
            .fetch1_reserve(fetch1_reserve),
            .fetch1_discard(fetch1_discard),
            .exec_can_reserve(1'b0),
            .decode_can_reserve_if_exec(1'b0),
            .decode_can_reserve_if_held(1'b0),
            .fetch1_reserve_if_exec(1'b0),
            .fetch1_reserve_if_held(1'b0),
            .can_reserve(can_reserve),
            .can_reserve_if_decode(),
            .can_reserve_if_held(),
            .decode_reserve(decode_reserve),
            .group_out(group_out),
            .prediction_out(prediction_out)
        );

        initial begin
            clk = 1'b0;
            n_rst = 1'b0;
            wait (turn == TURN);
            while (turn == TURN) begin
                #5;
                clk = ~clk;
            end
        end

        int cycle; // the cycle that ends at the next rising edge
        string case_name;

        always @(posedge clk) begin
            cycle <= cycle + 1;
        end

        bit failed; // the case has failed

        // A failed check ends its case: the next case starts, and the calling
        // process stays here.
        task automatic fail(input string what);
            if (!failed) begin
                $display("FAIL fetch2_tb %s cycle %0d: %s", case_name, cycle, what);
                failed = 1'b1;
                failures = failures + 1;
            end
            if (turn == TURN) begin
                turn = TURN + 1;
            end
            wait (turn == TURN);
        endtask

        task automatic end_case(input string name);
            if (!failed) begin
                $display("PASS fetch2_tb %s", name);
            end
            if (turn == TURN) begin
                turn = TURN + 1;
            end
        endtask

        localparam int PROGRAM_BYTES = 2048;
        `include "frontend_program.svh"
        `include "control_reference.svh"

        function automatic logic [LINE_BITS-1:0] line_data(input word_t address);
            logic [LINE_BITS-1:0] data;

            data = '0;
            for (int parcel = 0; parcel < FETCH1_LINE_BYTES / 2; parcel++) begin
                data[16 * parcel +: 16] = memory[address[10:1] + 10'(parcel)];
            end
            return data;
        endfunction

        // Line source.
        typedef struct packed {
            word_t address;
            word_t pc;
            stream_t stream;
            prediction_t prediction;
            int change;
            int run;
            logic stale; // a redirect came after the request
            logic [7:0] latency; // cycles at the head of the queue before the response
        } source_request_t;

        logic source_enable; // the case lets the source request
        int source_percent; // the source requests in a cycle with this probability
        logic source_gate; // drawn each cycle from source_percent
        int source_latencies [$]; // latencies of the next requests, queued by a case
        int source_latency_max; // otherwise 0..source_latency_max
        int source_long_percent; // or 8 cycles with this probability
        word_t source_address;
        stream_t source_stream;
        prediction_t source_prediction;
        int source_change; // stream changes followed so far
        int source_run; // position of the prediction followed last in this stream, from 1; 0 without one
        int source_predictions; // predictions seen on prediction_out
        int line_in_change; // of line_in's request
        int line_in_run;
        logic source_running;
        source_request_t [LIMIT-1:0] source_slots; // requests in flight, oldest first
        int source_count;
        int source_waited; // cycles the head request has waited

        function automatic int next_source_latency();
            if (source_latencies.size() != 0) begin
                return source_latencies.pop_front();
            end
            if (source_long_percent > 0 && $urandom_range(1, 100) <= source_long_percent) begin
                return 8;
            end
            return source_latency_max > 0 ? $urandom_range(0, source_latency_max) : 0;
        endfunction

        logic source_execute;
        logic source_predict;
        word_t redirected_address;
        stream_t redirected_stream;
        prediction_t redirected_prediction;
        int redirected_change;
        int redirected_run;
        logic redirected_running;
        logic source_response;

        always_comb begin : source_decision
            source_execute = branch_changes_stream(execute_branch.reason);
            source_predict = !source_execute && prediction_out.reason == BRANCH_PREDICTION &&
                prediction_out.new_stream == source_stream;
            redirected_address = source_address;
            redirected_stream = source_stream;
            redirected_prediction = source_prediction;
            redirected_change = source_change;
            redirected_run = source_run;
            redirected_running = source_running;
            if (source_execute) begin
                redirected_address = execute_branch.target;
                redirected_stream = execute_branch.new_stream;
                redirected_prediction = execute_branch.new_prediction;
                redirected_change = source_change + 1;
                redirected_run = 0;
                redirected_running = 1'b1;
            end
            else if (source_predict) begin
                redirected_address = prediction_out.target;
                redirected_stream = prediction_out.new_stream;
                redirected_prediction = prediction_out.new_prediction;
                redirected_run = source_predictions + 1;
                redirected_running = 1'b1;
            end
            source_response = source_count != 0 && source_waited >= int'(source_slots[0].latency);
            fetch1_discard = source_response && (source_slots[0].stale || source_execute || source_predict);
            fetch1_reserve = source_enable && source_gate && redirected_running && source_count < LIMIT && can_reserve;
        end

        always @(posedge clk) begin : source
            source_request_t request;
            int remaining;

            line_in <= '0;
            source_gate <= $urandom_range(1, 100) <= source_percent;
            if (n_rst) begin
                source_stream <= redirected_stream;
                source_prediction <= redirected_prediction;
                source_change <= redirected_change;
                source_run <= redirected_run;
                source_predictions <= source_predictions + int'(prediction_out.reason == BRANCH_PREDICTION);
                source_running <= redirected_running;
                source_address <= redirected_address;
                remaining = source_count;
                if (source_response) begin
                    if (!fetch1_discard) begin
                        line_in.valid <= 1'b1;
                        line_in.stream <= source_slots[0].stream;
                        line_in.prediction <= source_slots[0].prediction;
                        line_in_change <= source_slots[0].change;
                        line_in_run <= source_slots[0].run;
                        line_in.line_address <= source_slots[0].address;
                        line_in.pc <= source_slots[0].pc;
                        line_in.access_fault <= source_slots[0].address >= FAULT_BASE;
                        line_in.data <= source_slots[0].address >= FAULT_BASE ? '1 : line_data(source_slots[0].address);
                        if (source_slots[0].address >= FAULT_BASE) begin
                            source_running <= 1'b0;
                        end
                    end
                    for (int index = 0; index < LIMIT - 1; index++) begin
                        source_slots[index] <= source_slots[index + 1];
                        source_slots[index].stale <= source_slots[index + 1].stale || source_execute || source_predict;
                    end
                    remaining = remaining - 1;
                    source_waited <= 0;
                end
                else begin
                    for (int index = 0; index < LIMIT; index++) begin
                        source_slots[index].stale <= source_slots[index].stale || source_execute || source_predict;
                    end
                    if (source_count != 0) begin
                        source_waited <= source_waited + 1;
                    end
                end
                if (fetch1_reserve) begin
                    request.address = {redirected_address[31:3], 3'b000};
                    request.pc = redirected_address;
                    request.stream = redirected_stream;
                    request.prediction = redirected_prediction;
                    request.change = redirected_change;
                    request.run = redirected_run;
                    request.stale = 1'b0;
                    request.latency = 8'(next_source_latency());
                    source_slots[remaining] <= request;
                    source_address <= request.address + FETCH1_LINE_BYTES;
                    remaining = remaining + 1;
                end
                source_count <= remaining;
            end
        end

        // Decode side: 0 always ready, 1 blocked, 2 ready with decode_percent.
        int decode_mode;
        int decode_percent;

        always @(negedge clk) begin : decode_side
            case (decode_mode)
                0: begin
                    decode_can_reserve = 1'b1;
                end

                1: begin
                    decode_can_reserve = 1'b0;
                end

                default: begin
                    decode_can_reserve = $urandom_range(1, 100) <= decode_percent;
                end
            endcase
        end

        // Model of gem5 Fetch2.
        typedef struct packed {
            fetch_line_t line;
            int change;
            int run;
        } model_line_t;

        model_line_t model_lines [$];
        int model_reserved; // reserved slots whose lines have not arrived
        logic model_have_pc;
        word_t model_pc;
        int model_input_index; // byte offset into the head line
        int model_last_change; // gem5 lastStreamSeqNum
        int model_expected_change; // gem5 expectedStreamSeqNum
        prediction_t model_prediction; // gem5 predictionSeqNum as the ports show it
        logic [PREDICTOR_ID_W-2:0] model_next_id; // id the next prediction's record takes
        logic decoder_mid;
        logic decoder_done;
        logic decoder_out_of_bytes;
        word_t decoder_bits;
        fetched_group_t expected_group;
        branch_t expected_prediction;

        // Logs for the cases.
        typedef struct packed {
            int cycle;
            fetched_instruction_t lane;
            int index; // lane index in its group
        } out_entry_t;

        typedef struct packed {
            int cycle;
            fetch_line_t line;
        } arrival_entry_t;

        out_entry_t out_log [$];
        arrival_entry_t arrival_log [$];
        int reserves;
        int send_cycles [$]; // cycles with decode_reserve
        int reserve_cycles [$]; // cycles with fetch1_reserve
        int drops; // head lines of an older prediction dropped before extraction
        int blocked_drops; // the same while decode_can_reserve is low
        int taken_predictions; // the model's, and the run of the last one

        // gem5 compares the line's prediction number only in the stream of the
        // last taken prediction.
        function automatic logic older_prediction(input model_line_t head);
            return head.change == model_expected_change && head.run != taken_predictions;
        endfunction

        function automatic logic parcel_compressed(input logic [15:0] parcel);
            return parcel[1:0] != 2'b11;
        endfunction

        // Decoder::moreBytes on the machine word at the input index.
        task automatic more_bytes(input word_t word);
            if (model_pc[1:0] == 2'b00) begin
                decoder_bits = parcel_compressed(word[15:0]) ? {16'b0, word[15:0]} : word;
                decoder_out_of_bytes = !parcel_compressed(word[15:0]);
                decoder_done = 1'b1;
            end
            else if (decoder_mid) begin
                decoder_bits[31:16] = word[15:0];
                decoder_mid = 1'b0;
                decoder_out_of_bytes = 1'b0;
                decoder_done = 1'b1;
            end
            else begin
                decoder_bits = {16'b0, word[31:16]};
                decoder_mid = !parcel_compressed(word[31:16]);
                decoder_out_of_bytes = 1'b1;
                decoder_done = parcel_compressed(word[31:16]);
            end
        endtask

        task automatic pop_line();
            void'(model_lines.pop_front());
            model_input_index = 0;
        endtask

        task automatic compare_group();
            for (int lane = 0; lane < LANES; lane++) begin
                fetched_instruction_t seen;
                fetched_instruction_t expected;

                seen = group_out[lane];
                expected = expected_group[lane];
                if (seen.valid !== expected.valid || (expected.valid && (seen.pc !== expected.pc ||
                        seen.instruction !== expected.instruction || seen.compressed !== expected.compressed ||
                        seen.stream !== expected.stream || seen.prediction !== expected.prediction ||
                        seen.tried_predict !== expected.tried_predict ||
                        seen.predicted_taken !== expected.predicted_taken || seen.access_fault !== expected.access_fault ||
                        (expected.predicted_taken && seen.predicted_target !== expected.predicted_target)))) begin
                    fail($sformatf("group_out lane %0d: valid %b pc %h instruction %h compressed %b stream %0d prediction %0d tried %b taken %b target %h fault %b; expected valid %b pc %h instruction %h compressed %b stream %0d prediction %0d tried %b taken %b target %h fault %b",
                        lane, seen.valid, seen.pc, seen.instruction, seen.compressed, seen.stream, seen.prediction,
                        seen.tried_predict, seen.predicted_taken, seen.predicted_target, seen.access_fault, expected.valid,
                        expected.pc, expected.instruction, expected.compressed, expected.stream, expected.prediction,
                        expected.tried_predict, expected.predicted_taken, expected.predicted_target,
                        expected.access_fault));
                end
                if (expected.valid && expected.tried_predict) begin
                    // Without a record the lane names the record before it.
                    if (seen.predictor_id[PREDICTOR_ID_W-2:0] !==
                            model_next_id - (PREDICTOR_ID_W-1)'(!seen.predictor_id[PREDICTOR_ID_W-1])) begin
                        fail($sformatf("group_out lane %0d: predictor_id %h, the next record is %h", lane,
                            seen.predictor_id, model_next_id));
                    end
                    model_next_id = model_next_id + (PREDICTOR_ID_W-1)'(seen.predictor_id[PREDICTOR_ID_W-1]);
                end
            end
            if (prediction_out.reason !== expected_prediction.reason ||
                    (expected_prediction.reason !== BRANCH_NONE && prediction_out !== expected_prediction)) begin
                fail($sformatf("prediction_out reason %s target %h stream %0d prediction %0d, expected %s %h %0d %0d",
                    prediction_out.reason.name(), prediction_out.target, prediction_out.new_stream,
                    prediction_out.new_prediction, expected_prediction.reason.name(), expected_prediction.target,
                    expected_prediction.new_stream, expected_prediction.new_prediction));
            end
        endtask

        // The model evaluates each cycle at the next edge, when fetch2's
        // registered group_out and prediction_out for that cycle are visible: a
        // control instruction's predicted_taken and predicted_target come from
        // its group_out lane.
        typedef struct packed {
            logic valid;
            int cycle;
            fetch_line_t line_in;
            int line_in_change;
            int line_in_run;
            branch_t execute_branch;
            logic decode_can_reserve;
            logic fetch1_reserve;
            logic fetch1_discard;
            logic can_reserve;
            logic decode_reserve;
        } inputs_t;

        inputs_t pending; // the previous cycle's ports

        always @(posedge clk) begin : model
            inputs_t inputs;
            fetch_line_t line;
            model_line_t head;
            logic discard_line;
            logic emit;
            logic taken;
            logic predicted;
            int out;
            word_t word;
            fetched_instruction_t lane;
            fetched_group_t group;
            control_flags_t flags;
            branch_t next_prediction;
            out_entry_t entry;
            arrival_entry_t arrival;
            logic expect_can_reserve;

            if (!n_rst) begin
                pending = '0;
            end
            else begin
                for (int index = 0; index < LANES; index++) begin
                    if (group_out[index].valid) begin
                        entry.cycle = cycle;
                        entry.lane = group_out[index];
                        entry.index = index;
                        out_log.push_back(entry);
                    end
                end
                inputs = pending;
                pending.valid = 1'b1;
                pending.cycle = cycle;
                pending.line_in = line_in;
                pending.line_in_change = line_in_change;
                pending.line_in_run = line_in_run;
                pending.execute_branch = execute_branch;
                pending.decode_can_reserve = decode_can_reserve;
                pending.fetch1_reserve = fetch1_reserve;
                pending.fetch1_discard = fetch1_discard;
                pending.can_reserve = can_reserve;
                pending.decode_reserve = decode_reserve;
            end

            if (n_rst && inputs.valid) begin
                // setTail, then the execute branch (fetch2.cc:244-262).
                if (inputs.line_in.valid) begin
                    arrival.cycle = inputs.cycle;
                    arrival.line = inputs.line_in;
                    arrival_log.push_back(arrival);
                    head.line = inputs.line_in;
                    head.change = inputs.line_in_change;
                    head.run = inputs.line_in_run;
                    model_lines.push_back(head);
                    model_reserved--;
                end
                if (branch_changes_stream(inputs.execute_branch.reason)) begin
                    model_lines.delete();
                    model_input_index = 0;
                    model_have_pc = 1'b0;
                end
                if (inputs.execute_branch.tried_predict && inputs.execute_branch.reason != BRANCH_CORRECT) begin
                    model_next_id = inputs.execute_branch.predictor_id[PREDICTOR_ID_W-2:0] + 1'b1;
                end
                // Lines of an older prediction leave even while blocked
                // (fetch2.cc:268-287).
                while (model_lines.size() != 0 && older_prediction(model_lines[0])) begin
                    pop_line();
                    model_have_pc = 1'b0;
                    drops++;
                    blocked_drops = blocked_drops + int'(!inputs.decode_can_reserve);
                end

                // Packing loop (fetch2.cc:300-530).
                out = 0;
                taken = 1'b0;
                group = '0;
                next_prediction = '0;
                if (inputs.decode_can_reserve) begin
                    while (model_lines.size() != 0 && (model_lines[0].line.access_fault ||
                            model_input_index < FETCH1_LINE_BYTES) && out < LANES && !taken) begin
                        head = model_lines[0];
                        line = head.line;
                        discard_line = older_prediction(head);
                        if (!discard_line && (!model_have_pc || model_last_change != head.change)) begin
                            model_input_index = int'({line.pc[31:2], 2'b00} - line.line_address);
                            model_pc = line.pc;
                            model_have_pc = 1'b1;
                            decoder_mid = 1'b0;
                            decoder_done = 1'b0;
                            decoder_out_of_bytes = 1'b1;
                        end
                        emit = 1'b0;
                        lane = '0;
                        if (discard_line) begin
                            emit = 1'b0;
                        end
                        else if (line.access_fault) begin
                            emit = 1'b1;
                            lane.pc = model_pc;
                            lane.access_fault = 1'b1;
                            lane.instruction = decoder_mid ? line.line_address : model_pc;
                        end
                        else begin
                            word = line.data[8 * model_input_index +: 32];
                            if (!decoder_done) begin
                                more_bytes(word);
                            end
                            if (decoder_done) begin
                                emit = 1'b1;
                                lane.pc = model_pc;
                                lane.instruction = decoder_bits;
                                lane.compressed = parcel_compressed(decoder_bits[15:0]);
                                decoder_done = 1'b0;
                                model_pc = model_pc + (lane.compressed ? 32'd2 : 32'd4);
                            end
                            if (decoder_out_of_bytes) begin
                                model_input_index = model_input_index + 4;
                            end
                        end
                        if (emit) begin
                            lane.valid = 1'b1;
                            lane.stream = line.stream;
                            lane.prediction = model_prediction;
                            flags = reference_control(lane.instruction);
                            predicted = !lane.access_fault && flags.predicted;
                            lane.tried_predict = predicted;
                            if (predicted && group_out[out].valid && group_out[out].predicted_taken) begin
                                lane.predicted_taken = 1'b1;
                                lane.predicted_target = group_out[out].predicted_target;
                                taken = 1'b1;
                                next_prediction.reason = BRANCH_PREDICTION;
                                next_prediction.new_stream = line.stream;
                                next_prediction.new_prediction = model_prediction + 1'b1;
                                next_prediction.target = lane.predicted_target;
                                next_prediction.pc = lane.pc;
                                next_prediction.compressed = lane.compressed;
                                next_prediction.taken = 1'b1;
                                model_expected_change = head.change;
                                model_prediction = model_prediction + 1'b1;
                                taken_predictions++;
                            end
                            group[out] = lane;
                            out++;
                        end
                        model_last_change = head.change;
                        if (taken || line.access_fault) begin
                            model_lines.delete();
                            model_input_index = 0;
                            model_have_pc = 1'b0;
                        end
                        else if (discard_line) begin
                            pop_line();
                            model_have_pc = 1'b0;
                        end
                        else if (model_input_index == FETCH1_LINE_BYTES) begin
                            pop_line();
                        end
                    end
                end
                if (inputs.decode_reserve !== (out !== 0)) begin
                    fail($sformatf("decode_reserve %b in cycle %0d with %0d instructions extracted", inputs.decode_reserve,
                        inputs.cycle, out));
                end
                expect_can_reserve = model_reserved + model_lines.size() < CAPACITY;
                if (inputs.can_reserve !== expect_can_reserve) begin
                    fail($sformatf("can_reserve %b in cycle %0d with %0d reserved and %0d buffered lines",
                        inputs.can_reserve, inputs.cycle, model_reserved, model_lines.size()));
                end
                model_reserved = model_reserved + int'(inputs.fetch1_reserve) - int'(inputs.fetch1_discard);
                reserves = reserves + int'(inputs.fetch1_reserve);
                if (inputs.fetch1_reserve) begin
                    reserve_cycles.push_back(inputs.cycle);
                end
                if (inputs.decode_reserve) begin
                    send_cycles.push_back(inputs.cycle);
                end
                expected_group = group;
                expected_prediction = next_prediction;
                compare_group();
            end
        end

        // Execute side: execute_branch carries queued records in order, each in
        // the cycle after its due cycle. With auto_execute the stub also resolves
        // control instructions as gem5 Execute.
        logic auto_execute;
        int interrupt_percent;
        stream_t execute_stream; // execute's current stream
        prediction_t execute_prediction; // prediction number of the last instruction execute took
        branch_t execute_queue [$];
        int execute_due [$];
        int last_due;
        int outcomes;

        // Taken target of a jump or branch from its encoding; JALR forms jump to
        // a random line in the program.
        function automatic word_t jump_target(input fetched_instruction_t lane);
            word_t encoding;

            encoding = lane.instruction;
            if (lane.compressed) begin
                case ({encoding[15:13], encoding[1:0]})
                    5'b001_01, 5'b101_01: begin
                        return lane.pc + sign_extend({encoding[12], encoding[8], encoding[10:9], encoding[6], encoding[7],
                            encoding[2], encoding[11], encoding[5:3], 1'b0}, 12);
                    end

                    5'b110_01, 5'b111_01: begin
                        return lane.pc + sign_extend({encoding[12], encoding[6:5], encoding[2], encoding[11:10],
                            encoding[4:3], 1'b0}, 9);
                    end

                    default: begin
                        return word_t'($urandom_range(0, 32'h3f)) << 5;
                    end
                endcase
            end
            case (encoding[6:0])
                7'b1101111: begin
                    return lane.pc + sign_extend({encoding[31], encoding[19:12], encoding[20], encoding[30:21], 1'b0}, 21);
                end

                7'b1100011: begin
                    return lane.pc + sign_extend({encoding[31], encoding[7], encoding[30:25], encoding[11:8], 1'b0}, 13);
                end

                default: begin
                    return word_t'($urandom_range(0, 32'h3f)) << 5;
                end
            endcase
        endfunction

        task automatic queue_outcome(input branch_t record, input int delay);
            int due;

            due = cycle + delay;
            if (due <= last_due) begin
                due = last_due + 1;
            end
            last_due = due;
            execute_queue.push_back(record);
            execute_due.push_back(due);
            outcomes++;
        endtask

        // A trap entry or interrupt to a random address, an eighth of them in the
        // fault region.
        task automatic trap_entry();
            branch_t record;

            execute_stream = execute_stream + 1'b1;
            record = '0;
            record.reason = BRANCH_INTERRUPT;
            record.new_stream = execute_stream;
            record.new_prediction = execute_prediction;
            record.target = $urandom_range(1, 8) == 1 ? FAULT_BASE + (word_t'($urandom_range(0, 7)) << 1)
                : word_t'($urandom_range(0, 32'h3ff)) << 1;
            queue_outcome(record, $urandom_range(2, 5));
        endtask

        // Resolves one lane of execute's current stream (gem5
        // Execute::tryToBranch); a fetch fault enters a trap.
        task automatic resolve_lane(input fetched_instruction_t lane);
            logic actual_taken;
            word_t target;
            word_t fall_through;
            branch_t record;
            control_flags_t flags;

            execute_prediction = lane.prediction;
            if (lane.access_fault) begin
                trap_entry();
                return;
            end
            if (!lane.tried_predict) begin
                return;
            end
            flags = reference_control(lane.instruction);
            target = jump_target(lane);
            fall_through = lane.pc + (lane.compressed ? 32'd2 : 32'd4);
            actual_taken = flags.conditional ? $urandom_range(0, 1) == 1 : 1'b1;
            if (!actual_taken) begin
                target = fall_through;
            end
            record = '0;
            record.target = target;
            record.valid_instruction = 1'b1;
            record.tried_predict = 1'b1;
            record.pc = lane.pc;
            record.compressed = lane.compressed;
            record.conditional = flags.conditional;
            record.is_call = flags.is_call;
            record.is_return = flags.is_return;
            record.taken = actual_taken;
            record.predictor_id = lane.predictor_id;
            record.new_prediction = lane.prediction;
            if (lane.predicted_taken) begin
                if (!actual_taken) begin
                    record.reason = BRANCH_BAD_PREDICTION;
                end
                else if (lane.predicted_target != target) begin
                    record.reason = BRANCH_BAD_TARGET;
                end
                else begin
                    record.reason = BRANCH_CORRECT;
                end
            end
            else if (actual_taken) begin
                record.reason = BRANCH_UNPREDICTED;
            end
            else begin
                return;
            end
            if (branch_changes_stream(record.reason)) begin
                execute_stream = execute_stream + 1'b1;
            end
            record.new_stream = execute_stream;
            queue_outcome(record, $urandom_range(2, 5));
        endtask

        always @(posedge clk) begin : execute_stub
            execute_branch <= '0;
            if (n_rst && execute_due.size() != 0 && execute_due[0] <= cycle) begin
                execute_branch <= execute_queue.pop_front();
                void'(execute_due.pop_front());
            end
            if (n_rst && auto_execute) begin
                for (int lane = 0; lane < LANES; lane++) begin
                    if (group_out[lane].valid && group_out[lane].stream == execute_stream) begin
                        resolve_lane(group_out[lane]);
                    end
                end
                if (interrupt_percent > 0 && $urandom_range(1, 1000) <= interrupt_percent) begin
                    trap_entry();
                end
            end
        end

        task automatic reset_case(input string name);
            case_name = name;
            n_rst = 1'b0;
            clear_memory();
            source_enable = 1'b0;
            source_percent = 100;
            source_gate = 1'b1;
            source_latencies.delete();
            source_latency_max = 0;
            source_long_percent = 0;
            source_address = '0;
            source_stream = '0;
            source_prediction = '0;
            source_change = 0;
            source_run = 0;
            source_predictions = 0;
            source_running = 1'b1;
            source_slots = '0;
            source_count = 0;
            source_waited = 0;
            decode_mode = 0;
            decode_percent = 100;
            model_lines.delete();
            model_reserved = 0;
            model_have_pc = 1'b0;
            model_pc = '0;
            model_input_index = 0;
            model_last_change = 0;
            model_expected_change = 0;
            model_prediction = '0;
            model_next_id = '0;
            decoder_mid = 1'b0;
            decoder_done = 1'b0;
            decoder_out_of_bytes = 1'b1;
            decoder_bits = '0;
            expected_group = '0;
            expected_prediction = '0;
            out_log.delete();
            arrival_log.delete();
            reserves = 0;
            send_cycles.delete();
            reserve_cycles.delete();
            drops = 0;
            blocked_drops = 0;
            taken_predictions = 0;
            auto_execute = 1'b0;
            interrupt_percent = 0;
            execute_stream = '0;
            execute_prediction = '0;
            execute_queue.delete();
            execute_due.delete();
            last_due = 0;
            outcomes = 0;
            repeat (2) @(negedge clk);
            n_rst = 1'b1;
        endtask

        // Starts the source at address; the line memory holds the case's program.
        task automatic start_source(input word_t address);
            source_address = address;
            source_enable = 1'b1;
        endtask

        task automatic idle(input int count);
            repeat (count) begin
                @(negedge clk);
            end
        endtask

        // Queues a stream change to target for execute_branch in the next cycle.
        task automatic redirect(input branch_reason_t reason, input word_t target);
            branch_t record;

            execute_stream = execute_stream + 1'b1;
            record = '0;
            record.reason = reason;
            record.new_stream = execute_stream;
            record.new_prediction = model_prediction;
            record.target = target;
            queue_outcome(record, 0);
        endtask

        // The first logged lane with this pc at or after from_cycle.
        function automatic int find_out(input word_t pc, input int from_cycle);
            foreach (out_log[index]) begin
                if (out_log[index].lane.pc == pc && out_log[index].cycle >= from_cycle) begin
                    return index;
                end
            end
            return -1;
        endfunction

        function automatic int find_arrival(input word_t address, input int from_cycle);
            foreach (arrival_log[index]) begin
                if (arrival_log[index].line.line_address == address && arrival_log[index].cycle >= from_cycle) begin
                    return index;
                end
            end
            return -1;
        endfunction

        task automatic expect_out(input word_t pc, input int from_cycle, output int index);
            index = find_out(pc, from_cycle);
            if (index < 0) begin
                fail($sformatf("no instruction at %h left fetch2", pc));
            end
        endtask

        // The instruction at pc leaves fetch2 in cycle at_cycle in lane lane.
        task automatic expect_lane(input word_t pc, input int from_cycle, input int at_cycle, input int lane,
                input string what);
            int index;

            expect_out(pc, from_cycle, index);
            if (out_log[index].cycle !== at_cycle || out_log[index].index !== lane) begin
                fail($sformatf("%s: %h left in cycle %0d lane %0d, expected cycle %0d lane %0d", what, pc,
                    out_log[index].cycle, out_log[index].index, at_cycle, lane));
            end
        endtask

        // The instruction at pc is number position of a run that leaves fetch2 in
        // full groups from cycle first_cycle on.
        task automatic expect_order(input word_t pc, input int from_cycle, input int first_cycle, input int position,
                input string what);
            expect_lane(pc, from_cycle, first_cycle + position / LANES, position % LANES, what);
        endtask

        task automatic expect_arrival(input word_t address, input int from_cycle, output int arrival);
            int index;

            index = find_arrival(address, from_cycle);
            if (index < 0) begin
                fail($sformatf("line %h never reached fetch2", address));
            end
            arrival = arrival_log[index].cycle;
        endtask

        // An even offset whose target from pc stays in [0, FAULT_BASE - 2].
        function automatic int random_offset(input word_t pc);
            int offset;

            offset = 2 * $urandom_range(0, 64) - 64;
            if (int'(pc) + offset < 0 || int'(pc) + offset > int'(FAULT_BASE) - 2) begin
                offset = -offset;
            end
            return offset;
        endfunction

        // An encoding that is looked up and traps; the execute stub resolves it
        // as a jump to a random address.
        task automatic put_trapping();
            case ($urandom_range(0, 4))
                0: begin
                    put16(16'h8002); // c.jr with rs1 = x0
                end

                1: begin
                    put16(16'ha002 | 16'($urandom_range(0, 255) << 2)); // cm.jt, cm.jalt
                end

                2: begin
                    put32(32'h10200073); // sret
                end

                3: begin
                    put32(32'h00000073); // ecall
                end

                default: begin
                    put32(32'h0d0572d7); // vsetvli x5, x10, e32, m1, ta, ma
                end
            endcase
        endtask

        task automatic random_program();
            int roll;

            clear_memory();
            org(32'h0);
            while (here < FAULT_BASE) begin
                roll = $urandom_range(1, 100);
                if (roll <= 30) begin
                    put16(rvc_li(8 + $urandom_range(0, 7), $urandom_range(0, 31)));
                end
                else if (roll <= 55) begin
                    put32(rv_addi($urandom_range(1, 31), $urandom_range(0, 31), $urandom_range(0, 2047)));
                end
                else if (roll <= 62) begin
                    put16(rvc_jump($urandom_range(0, 1), random_offset(here)));
                end
                else if (roll <= 72) begin
                    put16(rvc_branch($urandom_range(0, 1), 8 + $urandom_range(0, 7), random_offset(here)));
                end
                else if (roll <= 77) begin
                    put16(rvc_register($urandom_range(0, 1), $urandom_range(0, 1) == 1 ? 1 : 5, 0));
                end
                else if (roll <= 84) begin
                    put32(rv_jal($urandom_range(0, 1) == 1 ? 1 : 0, random_offset(here)));
                end
                else if (roll <= 92) begin
                    put32(rv_branch(3'($urandom_range(0, 1)), $urandom_range(0, 31), $urandom_range(0, 31),
                        random_offset(here)));
                end
                else if (roll <= 95) begin
                    put_trapping();
                end
                else begin
                    put32(rv_jalr($urandom_range(0, 1) == 1 ? 1 : 0, $urandom_range(0, 1) == 1 ? 1 : 5, 0));
                end
            end
        endtask

        if (index == 0) begin : extract
            `include "fetch2_tb_extract.svh"

            initial begin : run
                wait (turn == TURN);
                case_extract();
                end_case("extract");
            end
        end

        if (index == 1) begin : straddle
            `include "fetch2_tb_straddle.svh"

            initial begin : run
                wait (turn == TURN);
                case_straddle();
                end_case("straddle");
            end
        end

        if (index == 2) begin : credit
            `include "fetch2_tb_credit.svh"

            initial begin : run
                wait (turn == TURN);
                case_credit();
                end_case("credit");
            end
        end

        if (index == 3) begin : prediction
            `include "fetch2_tb_prediction.svh"

            initial begin : run
                wait (turn == TURN);
                case_prediction();
                end_case("prediction");
            end
        end

        if (index == 4) begin : fault
            `include "fetch2_tb_fault.svh"

            initial begin : run
                wait (turn == TURN);
                case_fault();
                end_case("fault");
            end
        end

        if (index == 5) begin : stream
            `include "fetch2_tb_stream.svh"

            initial begin : run
                wait (turn == TURN);
                case_stream();
                end_case("stream");
            end
        end

        if (index == 6) begin : absent
            `include "fetch2_tb_absent.svh"

            initial begin : run
                wait (turn == TURN);
                case_absent();
                end_case("absent");
            end
        end

        if (index == 7) begin : lookups
            `include "fetch2_tb_lookups.svh"

            initial begin : run
                wait (turn == TURN);
                case_lookups();
                end_case("lookups");
            end
        end

        if (index == 8) begin : wrap
            `include "fetch2_tb_wrap.svh"

            initial begin : run
                wait (turn == TURN);
                case_wrap();
                end_case("wrap");
            end
        end

        if (index == 9) begin : random
            `include "fetch2_tb_random.svh"

            initial begin : run
                wait (turn == TURN);
                case_random();
                end_case("random");
            end
        end
    end

    initial begin : finish
        wait (turn == CASES);
        #1;
        if (failures != 0) begin
            $fatal(1, "fetch2_tb: %0d failed cases", failures);
        end
        $display("PASS fetch2_tb");
        $finish;
    end
endmodule
