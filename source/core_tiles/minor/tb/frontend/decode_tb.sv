`timescale 1ns/1ps
`include "pipeline_pkg.vh"

// decode alone against a cycle model of gem5's Decode::evaluate
// (src/cpu/minor/decode.cc:128-300) for an ISA without micro-op expansion.
// Stubs:
//   - fetch2: reserves a slot only with can_reserve, in a cycle the case
//     allows, and drives group_in in the next cycle with that group; groups
//     have their valid lanes first, as fetch2 sends them (a taken
//     prediction ends a group early)
//   - execute: execute_can_reserve always, never, or at random
// A second uop_decoder in the bench decodes the instructions the model
// selects; uop_decoder's own decoding is checked in uop_decoder_tb. Every
// cycle the bench requires the model's can_reserve and, one cycle later,
// group_out: every lane's valid, and for a valid lane the micro-op the
// reference decoder gives for the model's instruction (pc, instruction and
// fetch2's stream, prediction and predictor fields pass unchanged).
// Model rules: decode moves nothing while execute cannot reserve
// (decode.cc:128-140); otherwise it walks the head group from its lane index,
// skips an empty lane, emits an instruction as the next micro-op, pops a
// group once its last lane is passed and stops after OUT_LANES
// micro-ops (decode.cc:150-290); can_reserve is the input buffer's room
// after this cycle's pops, because gem5 evaluates decode before fetch2
// (pipeline.cc).
// Decode has no branch input: gem5 Decode passes instructions of every
// stream, and Execute discards old ones.
// The cases run in every trial, a set of buffer and lane counts: the core's
// own, one group, and each pair of one and two lanes. Packing and blocked need
// two lanes on both sides and three groups.
// Cases, each a named block with its own DUT and fixture:
//   packing (decode_tb_packing.svh): groups {i0,-}, {i1,i2}, {i3,-} buffered
//     while execute is blocked leave as {i0,i1}, {i2,i3}
//   credit (decode_tb_credit.svh): CAPACITY reservations fill the buffer; the
//     cycle that empties the head group frees a slot that fetch2 reserves in
//     that cycle
//   blocked (decode_tb_blocked.svh): a group whose lane 0 left keeps its
//     lane index while execute is blocked
//   streams (decode_tb_streams.svh): groups of changing streams and
//     predictions pass unchanged and in order
//   reset (decode_tb_reset.svh): groups buffered before a reset never leave
//   random (decode_tb_random.svh): random group sizes, fetch2 send rates and
//     execute backpressure
// Run: make sim source/core_tiles/minor/core.toml BENCH=decode_tb
module decode_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    localparam int TRIALS = 6;
    localparam int IN_LANE_COUNTS [TRIALS] = '{DECODE_WIDTH, 2, 1, 2, 1, 2};
    localparam int OUT_LANE_COUNTS [TRIALS] = '{EXECUTE_INPUT_WIDTH, 2, 2, 1, 1, 1};
    localparam int CAPACITIES [TRIALS] = '{DECODE_INPUT_BUFFER, 1, 3, 3, 1, 1};

    // Each case has its own DUT and fixture. The cases of the trials run one
    // after another, and a fixture's clock runs only in its turn.
    localparam int CASES = 6;
    int turn; // position of the running case of the running trial
    int failures; // failed cases

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        for (genvar index = 0; index < CASES; index++) begin : cases
            localparam int TURN = trial * CASES + index;
            localparam int IN_LANES = IN_LANE_COUNTS[trial];
            localparam int OUT_LANES = OUT_LANE_COUNTS[trial];
            localparam int CAPACITY = CAPACITIES[trial];
            localparam bit APPLIES = (index != 0 && index != 2) ||
                (IN_LANES == 2 && OUT_LANES == 2 && CAPACITY >= 3);

            typedef fetched_instruction_t [IN_LANES-1:0] in_group_t;

            logic clk;
            logic n_rst;
            in_group_t group_in;
            logic fetch2_reserve;
            logic execute_can_reserve;
            logic can_reserve;
            uop_t [OUT_LANES-1:0] group_out;

            decode #(
                .CAPACITY(CAPACITY),
                .IN_LANES(IN_LANES),
                .OUT_LANES(OUT_LANES)
            ) dut(
                .clk(clk),
                .n_rst(n_rst),
                .group_in(group_in),
                .fetch2_reserve(fetch2_reserve),
                .execute_can_reserve(execute_can_reserve),
                .can_reserve(can_reserve),
                .can_reserve_if_exec(),
                .can_reserve_if_held(),
                .group_out(group_out)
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
                    $display("FAIL decode_tb %s, %0d to %0d lanes, %0d groups, cycle %0d: %s", case_name, IN_LANES, OUT_LANES, CAPACITY,
                        cycle, what);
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
                    $display("PASS decode_tb %s", name);
                end
                if (turn == TURN) begin
                    turn = TURN + 1;
                end
            endtask

            localparam int PROGRAM_BYTES = 2048;
            `include "frontend_program.svh"

            // Fetch2 stub. A case queues groups; the stub reserves the head one when
            // send_gate and can_reserve are high.
            in_group_t send_queue [$];
            int send_count; // groups in send_queue
            int send_percent; // the stub tries to send in a cycle with this probability
            logic send_gate; // drawn each cycle from send_percent
            int number; // pc of the next generated instruction, divided by 4

            assign fetch2_reserve = send_gate && send_count != 0 && can_reserve;

            always @(posedge clk) begin : fetch2_stub
                group_in <= '0;
                send_gate <= $urandom_range(1, 100) <= send_percent;
                if (n_rst && fetch2_reserve) begin
                    group_in <= send_queue.pop_front();
                    send_count = send_count - 1;
                end
            end

            // Execute side: 0 always ready, 1 blocked, 2 ready with execute_percent,
            // 3 the values queued in execute_plan, then ready.
            int execute_mode;
            int execute_percent;
            logic execute_plan [$];

            always @(negedge clk) begin : execute_side
                case (execute_mode)
                    0: begin
                        execute_can_reserve = 1'b1;
                    end

                    1: begin
                        execute_can_reserve = 1'b0;
                    end

                    2: begin
                        execute_can_reserve = $urandom_range(1, 100) <= execute_percent;
                    end

                    default: begin
                        execute_can_reserve = execute_plan.size() != 0 ? execute_plan.pop_front() : 1'b1;
                    end
                endcase
            end

            function automatic word_t random_word();
                case ($urandom_range(0, 7))
                    0: begin
                        return {16'b0, rvc_li(8 + $urandom_range(0, 7), $urandom_range(0, 31))};
                    end

                    1: begin
                        return {16'b0, rvc_jump($urandom_range(0, 1), 2 * $urandom_range(0, 100) - 100)};
                    end

                    2: begin
                        return {16'b0, rvc_register(1'b0, 1, 0)};
                    end

                    3: begin
                        return rv_jal($urandom_range(0, 1) == 1 ? 1 : 0, 2 * $urandom_range(0, 100) - 100);
                    end

                    4: begin
                        return rv_branch(3'($urandom_range(0, 7)), $urandom_range(0, 31), $urandom_range(0, 31),
                            2 * $urandom_range(0, 100) - 100);
                    end

                    5: begin
                        return rv_jalr(0, 1, 0);
                    end

                    6: begin
                        return $urandom();
                    end

                    default: begin
                        return rv_addi($urandom_range(0, 31), $urandom_range(0, 31), $urandom_range(0, 4095));
                    end
                endcase
            endfunction

            // An instruction with a fresh pc and random fetch2 fields.
            function automatic fetched_instruction_t make_instruction(input stream_t stream, input prediction_t prediction);
                fetched_instruction_t instruction;
                word_t word;

                word = random_word();
                instruction = '0;
                instruction.valid = 1'b1;
                instruction.pc = word_t'(number) << 2;
                number++;
                instruction.compressed = word[1:0] != 2'b11;
                instruction.instruction = instruction.compressed ? {16'b0, word[15:0]} : word;
                instruction.stream = stream;
                instruction.prediction = prediction;
                instruction.tried_predict = $urandom_range(0, 1);
                instruction.predicted_taken = instruction.tried_predict && $urandom_range(0, 1) == 1;
                instruction.predicted_target = $urandom() & ~32'h1;
                instruction.predictor_id = predictor_id_t'($urandom());
                instruction.access_fault = $urandom_range(1, 20) == 1;
                if (instruction.access_fault) begin
                    instruction.compressed = 1'b0;
                    instruction.instruction = instruction.pc;
                end
                return instruction;
            endfunction

            // Queues a group with its first valid_lanes lanes filled.
            task automatic queue_group(input int valid_lanes, input stream_t stream, input prediction_t prediction);
                in_group_t group;

                group = '0;
                for (int lane = 0; lane < valid_lanes; lane++) begin
                    group[lane] = make_instruction(stream, prediction);
                end
                send_queue.push_back(group);
                send_count = send_count + 1;
            endtask

            // Model of gem5 Decode.
            in_group_t model_groups [$];
            int model_index; // gem5 inputIndex in the head group
            int model_reserved; // reserved slots whose group has not arrived
            fetched_instruction_t [OUT_LANES-1:0] expected_fetched;
            logic [OUT_LANES-1:0] expected_valid;
            uop_t [OUT_LANES-1:0] reference_uop;

            for (genvar lane = 0; lane < OUT_LANES; lane++) begin : references
                uop_decoder reference(.fetched(expected_fetched[lane]), .uop(reference_uop[lane]));
            end

            typedef struct {
                int cycle;
                int lane;
                word_t pc;
            } out_entry_t;

            out_entry_t out_log [$];
            int reserve_cycles [$];
            int accept_cycles [$]; // cycles with execute_can_reserve
            int full_releases; // cycles a full buffer popped and fetch2 reserved
            int held_index_cycles; // blocked cycles with a nonzero lane index

            function automatic logic group_valid(input in_group_t group);
                logic any;

                any = 1'b0;
                for (int lane = 0; lane < IN_LANES; lane++) begin
                    any = any | group[lane].valid;
                end
                return any;
            endfunction

            always @(posedge clk) begin : model
                int out;
                int popped;
                int occupancy;
                fetched_instruction_t instruction;
                fetched_instruction_t [OUT_LANES-1:0] selected;
                uop_t expected;
                out_entry_t entry;

                if (n_rst) begin
                    for (int lane = 0; lane < OUT_LANES; lane++) begin
                        expected = reference_uop[lane];
                        expected.valid = expected_valid[lane];
                        if (group_out[lane].valid !== expected_valid[lane] ||
                                (expected_valid[lane] && group_out[lane] !== expected)) begin
                            fail($sformatf("group_out lane %0d: valid %b pc %h instruction %h stream %0d kind %0d; expected valid %b pc %h instruction %h stream %0d kind %0d",
                                lane, group_out[lane].valid, group_out[lane].pc, group_out[lane].instruction,
                                group_out[lane].stream, group_out[lane].kind, expected_valid[lane], expected.pc,
                                expected.instruction, expected.stream, expected.kind));
                        end
                        if (group_out[lane].valid) begin
                            entry.cycle = cycle;
                            entry.lane = lane;
                            entry.pc = group_out[lane].pc;
                            out_log.push_back(entry);
                        end
                    end

                    if (group_valid(group_in)) begin
                        model_groups.push_back(group_in);
                        model_reserved--;
                    end
                    occupancy = model_reserved + model_groups.size();
                    out = 0;
                    popped = 0;
                    selected = '0;
                    if (execute_can_reserve) begin
                        accept_cycles.push_back(cycle);
                        while (model_groups.size() != 0 && out < OUT_LANES) begin
                            instruction = model_groups[0][model_index];
                            if (instruction.valid) begin
                                selected[out] = instruction;
                                out++;
                            end
                            model_index++;
                            if (model_index == IN_LANES) begin
                                void'(model_groups.pop_front());
                                model_index = 0;
                                popped++;
                            end
                        end
                    end
                    else if (model_index != 0) begin
                        held_index_cycles++;
                    end
                    if (can_reserve !== (occupancy - popped < CAPACITY)) begin
                        fail($sformatf("can_reserve %b with %0d reserved or buffered groups and %0d popped", can_reserve,
                            occupancy, popped));
                    end
                    if (fetch2_reserve) begin
                        reserve_cycles.push_back(cycle);
                        full_releases = full_releases + int'(occupancy == CAPACITY);
                    end
                    model_reserved = model_reserved + int'(fetch2_reserve);
                    expected_fetched = selected;
                    for (int lane = 0; lane < OUT_LANES; lane++) begin
                        expected_valid[lane] = lane < out;
                    end
                end
            end

            task automatic reset_case(input string name);
                case_name = name;
                n_rst = 1'b0;
                send_queue.delete();
                send_count = 0;
                send_percent = 100;
                send_gate = 1'b1;
                number = 0;
                execute_mode = 0;
                execute_percent = 100;
                execute_plan.delete();
                model_groups.delete();
                model_index = 0;
                model_reserved = 0;
                expected_fetched = '0;
                expected_valid = '0;
                out_log.delete();
                reserve_cycles.delete();
                accept_cycles.delete();
                full_releases = 0;
                held_index_cycles = 0;
                repeat (2) @(negedge clk);
                n_rst = 1'b1;
            endtask

            task automatic idle(input int count);
                repeat (count) begin
                    @(negedge clk);
                end
            endtask

            // The micro-op with this pc left in cycle at_cycle in lane lane.
            task automatic expect_lane(input word_t pc, input int at_cycle, input int lane, input string what);
                foreach (out_log[index]) begin
                    if (out_log[index].pc == pc) begin
                        if (out_log[index].cycle !== at_cycle || out_log[index].lane !== lane) begin
                            fail($sformatf("%s: %h left in cycle %0d lane %0d, expected cycle %0d lane %0d", what, pc,
                                out_log[index].cycle, out_log[index].lane, at_cycle, lane));
                        end
                        return;
                    end
                end
                fail($sformatf("%s: %h never left decode", what, pc));
            endtask

            // The first cycle at or after from_cycle in which execute accepted.
            function automatic int first_accept(input int from_cycle);
                foreach (accept_cycles[index]) begin
                    if (accept_cycles[index] >= from_cycle) begin
                        return accept_cycles[index];
                    end
                end
                return -1;
            endfunction

            // Waits until the stub has sent every queued group.
            task automatic drain_sends(input string what);
                for (int wait_cycles = 0; send_count != 0; wait_cycles++) begin
                    if (wait_cycles === 200) begin
                        fail($sformatf("%s: fetch2 could not send for 200 cycles", what));
                    end
                    idle(1);
                end
            endtask

            if (index == 0 && APPLIES) begin : packing
                `include "decode_tb_packing.svh"

                initial begin : run
                    wait (turn == TURN);
                    case_packing();
                    end_case($sformatf("packing, %0d to %0d lanes, %0d groups", IN_LANES, OUT_LANES, CAPACITY));
                end
            end

            if (index == 1) begin : credit
                `include "decode_tb_credit.svh"

                initial begin : run
                    wait (turn == TURN);
                    case_credit();
                    end_case($sformatf("credit, %0d to %0d lanes, %0d groups", IN_LANES, OUT_LANES, CAPACITY));
                end
            end

            if (index == 2 && APPLIES) begin : blocked
                `include "decode_tb_blocked.svh"

                initial begin : run
                    wait (turn == TURN);
                    case_blocked();
                    end_case($sformatf("blocked, %0d to %0d lanes, %0d groups", IN_LANES, OUT_LANES, CAPACITY));
                end
            end

            if (index == 3) begin : streams
                `include "decode_tb_streams.svh"

                initial begin : run
                    wait (turn == TURN);
                    case_streams();
                    end_case($sformatf("streams, %0d to %0d lanes, %0d groups", IN_LANES, OUT_LANES, CAPACITY));
                end
            end

            if (index == 4) begin : reset
                `include "decode_tb_reset.svh"

                initial begin : run
                    wait (turn == TURN);
                    case_reset();
                    end_case($sformatf("reset, %0d to %0d lanes, %0d groups", IN_LANES, OUT_LANES, CAPACITY));
                end
            end

            if (index == 5) begin : random
                `include "decode_tb_random.svh"

                initial begin : run
                    wait (turn == TURN);
                    case_random();
                    end_case($sformatf("random, %0d to %0d lanes, %0d groups", IN_LANES, OUT_LANES, CAPACITY));
                end
            end

            // A case that does not apply passes its turn on.
            if (!APPLIES) begin : skipped
                initial begin : run
                    wait (turn == TURN);
                    turn = turn + 1;
                end
            end
        end
    end

    initial begin : finish
        wait (turn == TRIALS * CASES);
        #1;
        if (failures != 0) begin
            $fatal(1, "decode_tb: %0d failed cases", failures);
        end
        $display("PASS decode_tb");
        $finish;
    end
endmodule
