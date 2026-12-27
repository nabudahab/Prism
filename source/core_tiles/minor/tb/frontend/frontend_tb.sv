`timescale 1ns/1ps
`include "pipeline_pkg.vh"
`include "frontend_pkg.vh"
`include "trap_causes_pkg.vh"

// frontend with RESET_PC 0, a behavioural line memory and an execute model.
// The line memory holds PROGRAM_BYTES of parcels from address 0 and answers a
// line lookup after a programmable wait (0 in exact runs); a line at or above
// FAULT_BASE, its end, answers with line_fault. The execute model accepts every
// micro-op group_out delivers, drops micro-ops of an old stream as gem5
// Execute does, and runs the rest on a reference interpreter: it checks pc,
// instruction, compressed and kind against the program, checks a fetch fault's
// cause, mtval and any_unit, requires tried_predict exactly on the encodings
// of control_reference.svh, and resolves control flow as gem5's
// Execute::tryToBranch (CORRECT, UNPREDICTED, BAD_PREDICTION, BAD_TARGET, and
// a trap entry to TRAP_VECTOR for a fault). Each branch record reaches fetch1
// and fetch2 RESOLVE cycles after its micro-op arrives (4 at BRANCH_DELAY 1:
// gem5 IntAlu issue I, commit I+3, eToF1 read in I+4), one record per cycle in
// order. The model presents a record on execute_branch BRANCH_DELAY-1 cycles
// before that, so every BRANCH_DELAY up to 4 gives the same run. A longer delay
// raises RESOLVE; the outcome counts of case reserved hold for every RESOLVE,
// and each comparison of the others, derived for 4, prints SKIP.
// The execute model resolves every predicted instruction by its kind and
// target. gem5 also redirects after an instruction that serializes (ECALL,
// MRET and the other predicted SYSTEM encodings). No program here executes
// one, so a pass says nothing about their resolution.
// Cases, each a named block with its own DUT and fixture,
// with programs written from address 0:
//   timing (frontend_tb_timing.svh): sequential refill rate, a learning loop,
//     and the loop with a slowed wrong-path line
//   mixed (frontend_tb_mixed.svh): 16/32-bit mixes with straddling
//     instructions and branch targets
//   calls (frontend_tb_calls.svh): calls and returns through the RAS and the
//     BTB, with the outcome of every branch checked against gem5's rules
//   fault (frontend_tb_fault.svh): fetch faults at a line start and in the
//     second half of a straddling instruction
//   credit (frontend_tb_credit.svh): execute's input buffer fills and one
//     released slot lets exactly one group through
//   hold (frontend_tb_hold.svh): a stream change while a line lookup is
//     held, hold_fetch is high and fetch2 holds half an instruction; the
//     stale line completes and is dropped
//   coincide (frontend_tb_coincide.svh): a stream change on execute_branch
//     in the cycle fetch1 sees a taken prediction to another target; needs a
//     BRANCH_DELAY of 1, SKIP otherwise
//   training (frontend_tb_training.svh): one squash releases four counter
//     changes, then one behind twelve saturated updates; the redirected
//     branch sees every one
//   reserved (frontend_tb_reserved.svh): an illegal parcel that gem5 predicts,
//     fetched behind a trap and dropped, trains a counter; executed, its trap
//     is predicted from the second time on
//   backlog (frontend_tb_backlog.svh): requests queued behind a slow first
//     line delay every later redirect and predicted-taken target
//   random (frontend_tb_random.svh): the timing, mixed, calls and fault programs under random line
//     waits, execute backpressure, hold_fetch and branch resolution delays
// In every case line_address stays stable while a lookup waits, and the
// first fetch2 instruction of each stream that execute starts has the
// stream change's target pc (every stream must appear in exact runs).
// Timing checks, in exact runs, observe fetch2's registered group
// (gem5's f2ToD latch): the first instruction of a new stream leaves fetch2
// redirect_gap cycles after the stream change reaches fetch1 (3; gem5: fetch1
// requests the target in the cycle it reads the branch, outputs the line in
// the next, fetch2 extracts in the one after), and the target of a correctly
// predicted taken branch leaves fetch2 taken_gap cycles after the branch: 3
// when fetch1 requests the target in the cycle after the prediction, 4 when
// FETCH1_FETCH_LIMIT requests are still in flight then. A target whose 32-bit
// instruction straddles its line takes SPACING more cycles. With room for two or
// more requests only the slowed-line run produces the 4-cycle case. With room
// for one (ROOM, the smaller of FETCH1_FETCH_LIMIT and FETCH2_INPUT_BUFFER) the
// target waits, after a stream change too, until the request in flight has its
// line, and the line behind a straddling target follows it after two cycles.
// Each checked predicted-taken branch's target must appear.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb
module frontend_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import frontend_pkg::*;

    localparam word_t TRAP_VECTOR = 32'h700;
    localparam int RESOLVE = BRANCH_DELAY > 4 ? BRANCH_DELAY : 4;
    localparam int CASE_CYCLES = 20000 + 1000 * BRANCH_DELAY;
    localparam int LIMIT = FETCH1_FETCH_LIMIT;
    // A request needs a place below FETCH1_FETCH_LIMIT and a slot of fetch2's
    // buffer (gem5 fetch1.cc:648-660), so the smaller one bounds the requests in
    // flight.
    localparam int ROOM = LIMIT < FETCH2_INPUT_BUFFER ? LIMIT : FETCH2_INPUT_BUFFER;
    // Cycles between a line that fetch2 uses up in its arrival cycle and the next.
    localparam int SPACING = ROOM > 1 ? 1 : 2;

    // Each case has its own DUT and fixture. The cases run one after another,
    // and a fixture's clock runs only in its turn.
    localparam int CASES = 11;
    int turn; // position of the running case
    int failures; // failed cases

    for (genvar index = 0; index < CASES; index++) begin : cases
        localparam int TURN = index;

        logic clk;
        logic n_rst;
        logic line_request;
        word_t line_address;
        logic line_hit;
        logic line_fault;
        logic [LINE_BITS-1:0] line_data;
        branch_t execute_branch;
        logic execute_can_reserve;
        logic random_can_reserve; // execute_can_reserve outside credit mode
        uop_group_t group_out;
        logic hold_fetch;
        logic fetch_idle;

        frontend #(.RESET_PC(32'h0)) dut(
            .clk(clk),
            .n_rst(n_rst),
            .line_request(line_request),
            .line_address(line_address),
            .line_hit(line_hit),
            .line_fault(line_fault),
            .line_data(line_data),
            .line_deferred(1'b0),
            .line_complete(1'b0),
            .line_complete_fault(1'b0),
            .line_complete_data('0),
            .execute_branch(execute_branch),
            .execute_can_reserve(execute_can_reserve),
            .group_out(group_out),
            .hold_fetch(hold_fetch),
            .fetch_idle(fetch_idle)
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

        int cycle; // the cycle that ends at the next edge
        string case_name;
        int redirects_checked;
        int taken_checked;

        always @(posedge clk) begin
            cycle <= cycle + 1;
        end

        bit failed; // the case has failed

        // A failed check ends its case: the next case starts, and the calling
        // process stays here.
        task automatic fail(input string what);
            if (!failed) begin
                $display("FAIL frontend_tb %s cycle %0d: %s", case_name, cycle, what);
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
                $display("PASS frontend_tb %s", name);
            end
            if (turn == TURN) begin
                turn = TURN + 1;
            end
        endtask

        logic stream_change; // a stream change reaches fetch1 and fetch2 in this cycle

        assign stream_change = branch_changes_stream(dut.delayed_branch.reason);

        // Run modes, set by each case before reset.
        logic exact; // no waits, no backpressure: timing checks apply
        int line_wait_max; // random line wait 0..line_wait_max
        word_t slow_line; // this line address waits slow_wait cycles
        int slow_wait;
        int accept_percent; // execute_can_reserve high with this probability
        int hold_percent; // hold_fetch high with this probability
        int resolve_extra_max; // extra random cycles before a branch record
        int taken_gap; // expected fetch2 gap after a correctly predicted taken branch
        int redirect_gap; // expected cycles from a stream change at fetch1 to its target leaving fetch2
        logic check_outcomes; // compare per-branch outcome counts with the case's table
        logic check_redirects; // check the target pc of every stream change
        logic redirect_timing; // with check_redirects: also its latency, and that every stream appears
        logic hold_forced; // hold_fetch high from the next cycle
        // Credit mode: execute_can_reserve follows a model of execute's input
        // buffer (EXECUTE_INPUT_BUFFER groups) that pops credit_pops groups per
        // cycle, or every group with credit_drain.
        logic credit_mode;
        int credit_pops;
        logic credit_drain;
        int credit_stored;
        logic credit_present;
        int credit_popped;
        // A stream change for the instruction at align_pc waits in front of
        // execute_branch until fetch2 sends a taken prediction, so both reach
        // fetch1 in the same cycle.
        logic align_armed;
        word_t align_pc;
        int aligned_redirects;

        // Cases training and reserved place instructions ALIAS bytes above the
        // branches whose counters they share.
        localparam int ALIAS = BP_COUNTERS > 1024 ? BP_COUNTERS : 1024; // a multiple of BP_COUNTERS
        localparam int PROGRAM_BYTES = index == 7 || index == 8 ? 2 * ALIAS : 2048;
        `include "frontend_program.svh"
        `include "control_reference.svh"

        // Reference interpreter.
        word_t registers [32];
        word_t reference_pc;

        task automatic write_register(input logic [4:0] rd, input word_t value);
            if (rd != 5'd0) begin
                registers[rd] = value;
            end
        endtask

        // Executes the subset the programs use and returns the next pc,
        // TRAP_VECTOR for an encoding that traps.
        task automatic reference_execute(input word_t pc, input word_t encoding, input logic compressed,
            output word_t next_pc, output uop_kind_t kind);
            word_t sequential;
            logic [4:0] rd;
            logic [4:0] rs1;
            logic [4:0] rs2;
            logic [4:0] rs1_prime;
            logic take;

            sequential = pc + (compressed ? 2 : 4);
            next_pc = sequential;
            kind = KIND_ALU;
            rd = encoding[11:7];
            rs1 = compressed ? encoding[11:7] : encoding[19:15];
            rs2 = compressed ? encoding[6:2] : encoding[24:20];
            rs1_prime = {2'b01, encoding[9:7]};
            if (compressed) begin
                case ({encoding[15:13], encoding[1:0]})
                    5'b000_01: begin
                        write_register(rd, registers[rd] + sign_extend({encoding[12], encoding[6:2]}, 6));
                    end

                    5'b010_01: begin
                        write_register(rd, sign_extend({encoding[12], encoding[6:2]}, 6));
                    end

                    5'b001_01, 5'b101_01: begin
                        kind = KIND_JAL;
                        if (!encoding[15]) begin
                            write_register(5'd1, sequential);
                        end
                        next_pc = pc + sign_extend({encoding[12], encoding[8], encoding[10:9], encoding[6], encoding[7],
                            encoding[2], encoding[11], encoding[5:3], 1'b0}, 12);
                    end

                    5'b110_01, 5'b111_01: begin
                        kind = KIND_BRANCH;
                        if ((registers[rs1_prime] != 0) == encoding[13]) begin
                            next_pc = pc + sign_extend({encoding[12], encoding[6:5], encoding[2], encoding[11:10],
                                encoding[4:3], 1'b0}, 9);
                        end
                    end

                    5'b100_10: begin
                        if (rs2 != 5'd0) begin
                            write_register(rd, encoding[12] ? registers[rd] + registers[rs2] : registers[rs2]);
                        end
                        else if (rs1 == 5'd0) begin
                            kind = encoding[12] ? KIND_EBREAK : KIND_FAULT;
                            next_pc = TRAP_VECTOR;
                        end
                        else begin
                            kind = KIND_JALR;
                            next_pc = registers[rs1] & ~32'h1;
                            if (encoding[12]) begin
                                write_register(5'd1, sequential);
                            end
                        end
                    end

                    default: begin
                        fail($sformatf("reference interpreter lacks parcel %h at %h", encoding[15:0], pc));
                    end
                endcase
            end
            else begin
                case (encoding[6:0])
                    7'b0010011: begin
                        write_register(rd, registers[rs1] + sign_extend(encoding[31:20], 12));
                    end

                    7'b0110011: begin
                        write_register(rd, registers[rs1] + registers[rs2]);
                    end

                    7'b1100011: begin
                        kind = KIND_BRANCH;
                        case (encoding[14:12])
                            3'b000: begin
                                take = registers[rs1] == registers[rs2];
                            end

                            3'b001: begin
                                take = registers[rs1] != registers[rs2];
                            end

                            default: begin
                                take = $signed(registers[rs1]) < $signed(registers[rs2]);
                            end
                        endcase
                        if (take) begin
                            next_pc = pc + sign_extend({encoding[31], encoding[7], encoding[30:25], encoding[11:8], 1'b0}, 13);
                        end
                    end

                    7'b1101111: begin
                        kind = KIND_JAL;
                        write_register(rd, sequential);
                        next_pc = pc + sign_extend({encoding[31], encoding[19:12], encoding[20], encoding[30:21], 1'b0}, 21);
                    end

                    7'b1100111: begin
                        kind = KIND_JALR;
                        next_pc = (registers[rs1] + sign_extend(encoding[31:20], 12)) & ~32'h1;
                        write_register(rd, sequential);
                    end

                    default: begin
                        fail($sformatf("reference interpreter lacks %h at %h", encoding, pc));
                    end
                endcase
            end
        endtask

        // Execute model state and logs.
        stream_t execute_stream;
        logic running;
        logic done;
        word_t done_pc;
        branch_t pending_branch [$];
        int pending_due [$];
        int last_due;

        typedef struct {
            word_t pc;
            stream_t stream;
            prediction_t prediction;
            int cycle;
        } instruction_entry_t;

        typedef struct {
            int cycle;
            stream_t stream;
            word_t target;
        } redirect_entry_t;

        instruction_entry_t fetch2_log [$]; // fetch2's registered group
        instruction_entry_t arrival_log [$]; // correct-path micro-ops at execute, in order
        redirect_entry_t redirect_log [$]; // stream changes, by the cycle they reach fetch1
        int taken_log [$]; // fetch2_log index of each correctly predicted taken branch
        int outcomes [logic [35:0]]; // branch records by {reason, pc}
        int wrong_path; // old-stream micro-ops dropped by the model
        logic requested [int]; // by cycle: a line request was in flight

        function automatic void count(input branch_reason_t reason, input word_t pc);
            if (outcomes.exists({reason, pc})) begin
                outcomes[{reason, pc}] = outcomes[{reason, pc}] + 1;
            end
            else begin
                outcomes[{reason, pc}] = 1;
            end
        endfunction

        function automatic int counted(input branch_reason_t reason, input word_t pc);
            return outcomes.exists({reason, pc}) ? outcomes[{reason, pc}] : 0;
        endfunction

        task automatic queue_branch(input branch_t record);
            int due;

            due = cycle + RESOLVE - (BRANCH_DELAY - 1) + (resolve_extra_max > 0 ? $urandom_range(0, resolve_extra_max) : 0);
            if (due <= last_due) begin
                due = last_due + 1;
            end
            last_due = due;
            pending_branch.push_back(record);
            pending_due.push_back(due);
        endtask

        // Runs one correct-path micro-op that arrived in this cycle.
        task automatic execute_uop(input uop_t uop);
            logic fault;
            word_t mtval;
            logic compressed;
            word_t encoding;
            word_t next_pc;
            uop_kind_t kind;
            logic taken;
            control_flags_t flags;
            branch_t record;
            instruction_entry_t arrival;

            if (uop.pc !== reference_pc) begin
                fail($sformatf("micro-op pc %h, program order expects %h", uop.pc, reference_pc));
            end
            arrival.pc = uop.pc;
            arrival.stream = uop.stream;
            arrival.prediction = uop.prediction;
            arrival.cycle = cycle;
            arrival_log.push_back(arrival);
            reference_fetch(reference_pc, fault, mtval, compressed, encoding);
            record = '0;
            record.pc = uop.pc;
            record.compressed = uop.compressed;
            record.new_prediction = uop.prediction;
            if (fault) begin
                if (uop.kind !== KIND_FAULT || uop.fault_cause !== trap_causes_pkg::INSTRUCTION_ACCESS_FAULT[7:0] ||
                    uop.imm !== mtval || uop.any_unit !== 1'b1 || uop.no_cost !== 1'b0) begin
                    fail($sformatf("fetch fault at %h: kind %s cause %0d mtval %h any_unit %b no_cost %b, expected mtval %h",
                        uop.pc, uop.kind.name(), uop.fault_cause, uop.imm, uop.any_unit, uop.no_cost, mtval));
                end
                execute_stream = execute_stream + 1'b1;
                record.reason = BRANCH_INTERRUPT;
                record.new_stream = execute_stream;
                record.target = TRAP_VECTOR;
                queue_branch(record);
                reference_pc = TRAP_VECTOR;
                return;
            end
            if (uop.instruction !== encoding || uop.compressed !== compressed) begin
                fail($sformatf("pc %h: instruction %h compressed %b, expected %h %b", uop.pc, uop.instruction,
                    uop.compressed, encoding, compressed));
            end
            if (reference_pc == done_pc) begin
                done = 1'b1;
            end
            reference_execute(reference_pc, encoding, compressed, next_pc, kind);
            if (uop.kind !== kind) begin
                fail($sformatf("pc %h: kind %s, expected %s", uop.pc, uop.kind.name(), kind.name()));
            end
            flags = reference_control(encoding);
            if (uop.tried_predict !== flags.predicted || uop.is_call !== flags.is_call ||
                uop.is_return !== flags.is_return || $isunknown(uop.predicted_taken)) begin
                fail($sformatf("pc %h: instruction %h tried_predict %b is_call %b is_return %b predicted_taken %b, expected %b %b %b",
                    uop.pc, uop.instruction, uop.tried_predict, uop.is_call, uop.is_return, uop.predicted_taken,
                    flags.predicted, flags.is_call, flags.is_return));
            end
            taken = next_pc != reference_pc + (compressed ? 2 : 4);
            reference_pc = next_pc;
            record.valid_instruction = 1'b1;
            record.tried_predict = uop.tried_predict;
            record.conditional = kind == KIND_BRANCH;
            record.indirect = kind == KIND_JALR;
            record.is_call = uop.is_call;
            record.is_return = uop.is_return;
            record.taken = taken;
            record.predictor_id = uop.predictor_id;
            record.target = next_pc;
            record.new_stream = execute_stream;
            if (uop.tried_predict && uop.predicted_taken) begin
                if (!taken) begin
                    record.reason = BRANCH_BAD_PREDICTION;
                    count(BRANCH_BAD_PREDICTION, uop.pc);
                end
                else if (uop.predicted_target !== next_pc) begin
                    record.reason = BRANCH_BAD_TARGET;
                    count(BRANCH_BAD_TARGET, uop.pc);
                end
                else begin
                    record.reason = BRANCH_CORRECT;
                    count(BRANCH_CORRECT, uop.pc);
                    for (int index = fetch2_log.size() - 1; index >= 0; index--) begin
                        if (fetch2_log[index].pc == uop.pc && fetch2_log[index].stream == uop.stream &&
                            fetch2_log[index].prediction == uop.prediction) begin
                            taken_log.push_back(index);
                            break;
                        end
                    end
                end
            end
            else if (taken) begin
                record.reason = BRANCH_UNPREDICTED;
                count(BRANCH_UNPREDICTED, uop.pc);
            end
            if (branch_changes_stream(record.reason)) begin
                execute_stream = execute_stream + 1'b1;
                record.new_stream = execute_stream;
            end
            if (record.reason != BRANCH_NONE) begin
                queue_branch(record);
            end
        endtask

        always @(posedge clk) begin : execute_model
            instruction_entry_t fetched_entry;

            if (n_rst && running) begin
                requested[cycle] = line_request;
                for (int lane = 0; lane < DECODE_WIDTH; lane++) begin
                    if (dut.fetched[lane].valid) begin
                        fetched_entry.pc = dut.fetched[lane].pc;
                        fetched_entry.stream = dut.fetched[lane].stream;
                        fetched_entry.prediction = dut.fetched[lane].prediction;
                        fetched_entry.cycle = cycle;
                        fetch2_log.push_back(fetched_entry);
                    end
                end
                for (int lane = 0; lane < EXECUTE_INPUT_WIDTH; lane++) begin
                    if (group_out[lane].valid && !done) begin
                        if (group_out[lane].stream !== execute_stream) begin
                            wrong_path = wrong_path + 1;
                        end
                        else begin
                            execute_uop(group_out[lane]);
                        end
                    end
                end
                // A record due in the next cycle is presented there, unless it
                // waits for alignment with a prediction.
                execute_branch <= '0;
                if (pending_due.size() != 0 && pending_due[0] <= cycle + 1) begin
                    if (align_armed && pending_branch[0].pc == align_pc && branch_changes_stream(pending_branch[0].reason)) begin
                        if (dut.fetch2_stage.send && dut.fetch2_stage.taken) begin
                            align_armed = 1'b0;
                            aligned_redirects++;
                            present_branch();
                        end
                    end
                    else begin
                        present_branch();
                    end
                end
                random_can_reserve <= exact || $urandom_range(1, 100) <= accept_percent;
                hold_fetch <= hold_forced || (!exact && $urandom_range(1, 100) <= hold_percent);
                credit_stored <= credit_stored + int'(credit_present) - credit_popped;
            end
        end

        // Presents the oldest pending record on execute_branch in the next cycle.
        task automatic present_branch();
            branch_t record;
            redirect_entry_t entry;

            record = pending_branch.pop_front();
            void'(pending_due.pop_front());
            execute_branch <= record;
            if (branch_changes_stream(record.reason)) begin
                entry.cycle = cycle + BRANCH_DELAY;
                entry.stream = record.new_stream;
                entry.target = record.target;
                redirect_log.push_back(entry);
            end
        endtask

        // Execute's input buffer in credit mode: gem5 inputBuffer.canReserve()
        // after this cycle's pops, counting the group arriving now.
        always_comb begin : credit_buffer
            credit_present = 1'b0;
            for (int lane = 0; lane < EXECUTE_INPUT_WIDTH; lane++) begin
                credit_present = credit_present || group_out[lane].valid;
            end
            credit_popped = credit_drain ? credit_stored + int'(credit_present) : credit_pops;
            if (credit_popped > credit_stored + int'(credit_present)) begin
                credit_popped = credit_stored + int'(credit_present);
            end
        end

        assign execute_can_reserve = credit_mode ? credit_stored + int'(credit_present) - credit_popped < EXECUTE_INPUT_BUFFER
            : random_can_reserve;

        // A waiting line lookup holds its address.
        logic lookup_waiting;
        word_t waiting_address;

        always @(posedge clk) begin : line_port_check
            if (n_rst && lookup_waiting && (line_request !== 1'b1 || line_address !== waiting_address)) begin
                fail($sformatf("line lookup of %h waiting since the last cycle changed to request %b address %h",
                    waiting_address, line_request, line_address));
            end
            lookup_waiting <= n_rst && line_request && !line_hit;
            waiting_address <= line_address;
        end

        // Line memory: the oldest request waits, then hits.
        int line_waited;
        int line_wait;

        always_comb begin : line_answer
            int required;

            required = slow_wait > 0 && line_address == slow_line ? slow_wait : line_wait;
            line_hit = line_request && line_waited >= required;
            line_fault = line_address >= FAULT_BASE;
            line_data = '0;
            if (!line_fault) begin
                for (int parcel = 0; parcel < FETCH1_LINE_BYTES / 2; parcel++) begin
                    line_data[16 * parcel +: 16] = memory[line_address[31:1] + parcel];
                end
            end
        end

        always @(posedge clk) begin : line_memory
            if (line_request && line_hit) begin
                line_waited <= 0;
                line_wait <= line_wait_max > 0 ? $urandom_range(0, line_wait_max) : 0;
            end
            else if (line_request) begin
                line_waited <= line_waited + 1;
            end
        end

        task automatic reset_case(input string name, input logic exact_run);
            case_name = name;
            exact = exact_run;
            n_rst = 1'b0;
            running = 1'b0;
            done = 1'b0;
            done_pc = 32'hffff_fffe;
            execute_stream = '0;
            execute_branch = '0;
            random_can_reserve = 1'b1;
            hold_fetch = 1'b0;
            hold_forced = 1'b0;
            credit_mode = 1'b0;
            credit_pops = 0;
            credit_drain = 1'b0;
            credit_stored = 0;
            align_armed = 1'b0;
            align_pc = '0;
            aligned_redirects = 0;
            lookup_waiting = 1'b0;
            line_waited = 0;
            line_wait = 0;
            line_wait_max = exact_run ? 0 : 3;
            slow_line = '0;
            slow_wait = 0;
            accept_percent = exact_run ? 100 : 70;
            hold_percent = exact_run ? 0 : 5;
            resolve_extra_max = exact_run ? 0 : 3;
            taken_gap = 3;
            redirect_gap = 3;
            check_outcomes = exact_run && RESOLVE == 4;
            check_redirects = 1'b1;
            redirect_timing = exact_run;
            pending_branch.delete();
            pending_due.delete();
            last_due = 0;
            fetch2_log.delete();
            arrival_log.delete();
            redirect_log.delete();
            taken_log.delete();
            outcomes.delete();
            requested.delete();
            wrong_path = 0;
            for (int index = 0; index < 32; index++) begin
                registers[index] = '0;
            end
            reference_pc = '0;
            clear_memory();
        endtask

        int run_start;

        // Releases reset and starts the execute model.
        task automatic start_run();
            @(negedge clk);
            n_rst = 1'b1;
            running = 1'b1;
            run_start = cycle;
        endtask

        // Runs until the model executes done_pc, then checks the logs.
        task automatic finish_run();
            while (!done) begin
                @(negedge clk);
                if (cycle - run_start > CASE_CYCLES) begin
                    fail($sformatf("program did not reach %h (reference pc %h)", done_pc, reference_pc));
                end
            end
            repeat (8) @(negedge clk);
            running = 1'b0;
            redirects_checked = 0;
            taken_checked = 0;
            if (check_redirects) begin
                check_redirect_timing();
            end
            if (exact) begin
                check_taken_timing();
            end
            $display("frontend_tb %s: %0d instructions, %0d wrong-path micro-ops, %0d redirects and %0d predicted-taken timings checked",
                case_name, arrival_log.size(), wrong_path, redirects_checked, taken_checked);
        endtask

        task automatic run_case();
            start_run();
            finish_run();
        endtask

        // With one request in flight at most, the cycles from from_cycle on in
        // which fetch1 cannot request a line.
        function automatic int slot_wait(input int from_cycle);
            int waited;

            waited = 0;
            while (ROOM == 1 && requested.exists(from_cycle + waited) && requested[from_cycle + waited]) begin
                waited++;
            end
            return waited;
        endfunction

        // The first fetch2 instruction of each new stream has the target pc
        // and, with redirect_timing, leaves fetch2 redirect_gap cycles after the
        // stream change reaches fetch1, SPACING more when it straddles a line.
        task automatic check_redirect_timing();
            foreach (redirect_log[index]) begin
                int expected;
                int observed;
                word_t observed_pc;

                expected = redirect_log[index].cycle + redirect_gap + slot_wait(redirect_log[index].cycle) +
                    SPACING * int'(straddles(redirect_log[index].target));
                observed = -1;
                observed_pc = '0;
                foreach (fetch2_log[entry]) begin
                    if (observed < 0 && fetch2_log[entry].cycle >= redirect_log[index].cycle &&
                        fetch2_log[entry].stream == redirect_log[index].stream) begin
                        observed = fetch2_log[entry].cycle;
                        observed_pc = fetch2_log[entry].pc;
                    end
                end
                if (observed < 0) begin
                    if (redirect_timing) begin
                        fail($sformatf("redirect to %h reaching fetch1 in cycle %0d: no instruction of stream %0d left fetch2",
                            redirect_log[index].target, redirect_log[index].cycle, redirect_log[index].stream));
                    end
                end
                else begin
                    redirects_checked++;
                    if (observed_pc !== redirect_log[index].target) begin
                        fail($sformatf("redirect to %h reaching fetch1 in cycle %0d: stream %0d starts at %h",
                            redirect_log[index].target, redirect_log[index].cycle, redirect_log[index].stream,
                            observed_pc));
                    end
                    if (redirect_timing && observed !== expected) begin
                        fail($sformatf("redirect to %h reaching fetch1 in cycle %0d: target left fetch2 in %0d, expected %0d",
                            redirect_log[index].target, redirect_log[index].cycle, observed, expected));
                    end
                end
            end
        endtask

        // The target of a correctly predicted taken branch leaves fetch2
        // taken_gap cycles after the branch, SPACING more when it straddles.
        task automatic check_taken_timing();
            foreach (taken_log[index]) begin
                instruction_entry_t branch;
                int expected;
                int observed;
                word_t target;

                branch = fetch2_log[taken_log[index]];
                observed = -1;
                target = '0;
                for (int entry = taken_log[index] + 1; entry < fetch2_log.size(); entry++) begin
                    if (observed < 0 && fetch2_log[entry].stream == branch.stream &&
                        fetch2_log[entry].prediction == branch.prediction + 1'b1) begin
                        observed = fetch2_log[entry].cycle;
                        target = fetch2_log[entry].pc;
                    end
                end
                expected = branch.cycle + (ROOM > 1 ? taken_gap : 3 + slot_wait(branch.cycle)) +
                    SPACING * int'(straddles(target));
                if (observed < 0) begin
                    fail($sformatf("predicted branch %h left fetch2 in %0d; its target never did", branch.pc, branch.cycle));
                end
                taken_checked++;
                if (observed !== expected) begin
                    fail($sformatf("predicted branch %h left fetch2 in %0d, target %h in %0d, expected %0d",
                        branch.pc, branch.cycle, target, observed, expected));
                end
            end
        endtask

        task automatic expect_outcomes(input word_t pc, input int expected_unpredicted, input int expected_correct,
            input int expected_bad_prediction, input int expected_bad_target);
            if (!check_outcomes) begin
                $display("SKIP frontend_tb %s: the outcome counts of branch %h are derived for a resolution after 4 cycles, not %0d",
                    case_name, pc, RESOLVE);
                return;
            end
            if (counted(BRANCH_UNPREDICTED, pc) !== expected_unpredicted || counted(BRANCH_CORRECT, pc) !== expected_correct ||
                counted(BRANCH_BAD_PREDICTION, pc) !== expected_bad_prediction ||
                counted(BRANCH_BAD_TARGET, pc) !== expected_bad_target) begin
                fail($sformatf("branch %h outcomes unpredicted/correct/bad prediction/bad target %0d/%0d/%0d/%0d, expected %0d/%0d/%0d/%0d",
                    pc, counted(BRANCH_UNPREDICTED, pc), counted(BRANCH_CORRECT, pc), counted(BRANCH_BAD_PREDICTION, pc),
                    counted(BRANCH_BAD_TARGET, pc),
                    expected_unpredicted, expected_correct, expected_bad_prediction, expected_bad_target));
            end
        endtask

        task automatic expect_register(input int index, input word_t value);
            if (registers[index] !== value) begin
                fail($sformatf("x%0d = %h, expected %h", index, registers[index], value));
            end
        endtask

        // Programs that more than one case runs.
        task automatic load_loop();
            org(32'h0);
            put32(rv_addi(5, 0, 10)); // 0x000 addi x5, x0, 10
            put32(rv_addi(6, 0, 0)); // 0x004 addi x6, x0, 0
            put32(rv_addi(5, 5, -1)); // 0x008 loop: addi x5, x5, -1
            put32(rv_branch(3'b001, 5, 0, -4)); // 0x00c bne x5, x0, loop
            done_pc = here;
            put32(rv_addi(0, 0, 0)); // 0x010 done: nop
        endtask

        task automatic load_mixed();
            org(32'h0);
            put16(rvc_li(8, 1)); // 0x000 c.li x8, 1
            put32(rv_addi(9, 0, 2)); // 0x002 addi x9, x0, 2
            put32(rv_addi(10, 0, 3)); // 0x006 addi x10, x0, 3 (straddles 0x000/0x008)
            put16(rvc_addi(8, 1)); // 0x00a c.addi x8, 1
            put32(rv_addi(11, 8, 4)); // 0x00c addi x11, x8, 4
            put16(rvc_register(1'b0, 12, 8)); // 0x010 c.mv x12, x8
            put16(rvc_register(1'b1, 12, 9)); // 0x012 c.add x12, x9
            put32(rv_add(13, 12, 10)); // 0x014 add x13, x12, x10
            put16(rvc_li(14, 5)); // 0x018 c.li x14, 5
            put32(rv_addi(15, 14, 1)); // 0x01a addi x15, x14, 1
            put32(rv_addi(15, 15, 1)); // 0x01e addi x15, x15, 1 (straddles 0x018/0x020)
            put16(rvc_jump(1'b0, 32'h036 - 32'h022)); // 0x022 c.j 0x036
            org(32'h036);
            put32(rv_addi(7, 0, 7)); // 0x036 addi x7, x0, 7 (straddles 0x030/0x038)
            put16(rvc_li(8, 6)); // 0x03a c.li x8, 6
            put16(rvc_addi(0, 0)); // 0x03c c.nop
            put32(rv_addi(9, 9, 1)); // 0x03e loop: addi x9, x9, 1 (straddles 0x038/0x040)
            put16(rvc_addi(8, -1)); // 0x042 c.addi x8, -1
            put16(rvc_branch(1'b1, 8, 32'h03e - 32'h044)); // 0x044 c.bnez x8, loop
            done_pc = here;
            put16(rvc_addi(0, 0)); // 0x046 done: c.nop
        endtask

        task automatic load_calls();
            org(32'h0);
            put32(rv_addi(5, 0, 6)); // 0x000 addi x5, x0, 6
            put32(rv_addi(6, 0, 0)); // 0x004 addi x6, x0, 0
            put32(rv_jal(1, 32'h040 - 32'h008)); // 0x008 loop: jal x1, 0x040
            put16(rvc_jump(1'b1, 32'h060 - 32'h00c)); // 0x00c c.jal 0x060
            put16(rvc_addi(5, -1)); // 0x00e c.addi x5, -1
            put32(rv_branch(3'b001, 5, 0, -8)); // 0x010 bne x5, x0, loop
            done_pc = here;
            put32(rv_addi(0, 0, 0)); // 0x014 done: nop
            org(32'h040);
            put32(rv_addi(6, 6, 1)); // 0x040 addi x6, x6, 1
            put32(rv_jalr(0, 1, 0)); // 0x044 jalr x0, 0(x1)
            org(32'h060);
            put16(rvc_addi(6, 2)); // 0x060 c.addi x6, 2
            put16(rvc_register(1'b0, 1, 0)); // 0x062 c.jr x1
        endtask

        task automatic load_fault();
            org(32'h0);
            put32(rv_jal(0, FAULT_BASE)); // 0x000 jal x0, FAULT_BASE
            org(TRAP_VECTOR);
            put32(rv_addi(7, 7, 1)); // 0x700 addi x7, x7, 1
            put32(rv_addi(8, 0, 2)); // 0x704 addi x8, x0, 2
            put32(rv_branch(3'b000, 7, 8, 32'h714 - 32'h708)); // 0x708 beq x7, x8, done
            put32(rv_jal(0, FAULT_BASE - 4 - 32'h70c)); // 0x70c jal x0, FAULT_BASE-4
            org(32'h714);
            done_pc = here;
            put32(rv_addi(0, 0, 0)); // 0x714 done: nop
            org(FAULT_BASE - 4);
            put16(rvc_addi(9, 1)); // 0x7fc c.addi x9, 1
            put32(rv_addi(10, 10, 1)); // 0x7fe addi x10, x10, 1 (second half at 0x800 faults)
        endtask

        if (index == 0) begin : timing
            `include "frontend_tb_timing.svh"

            initial begin : run
                wait (turn == TURN);
                case_timing();
                end_case("timing");
            end
        end

        if (index == 1) begin : mixed
            `include "frontend_tb_mixed.svh"

            initial begin : run
                wait (turn == TURN);
                case_mixed();
                end_case("mixed");
            end
        end

        if (index == 2) begin : calls
            `include "frontend_tb_calls.svh"

            initial begin : run
                wait (turn == TURN);
                case_calls();
                end_case("calls");
            end
        end

        if (index == 3) begin : fault
            `include "frontend_tb_fault.svh"

            initial begin : run
                wait (turn == TURN);
                case_fault();
                end_case("fault");
            end
        end

        if (index == 4) begin : credit
            `include "frontend_tb_credit.svh"

            initial begin : run
                wait (turn == TURN);
                case_credit();
                end_case("credit");
            end
        end

        if (index == 5) begin : hold
            `include "frontend_tb_hold.svh"

            initial begin : run
                wait (turn == TURN);
                case_hold();
                end_case("hold");
            end
        end

        if (index == 6) begin : coincide
            `include "frontend_tb_coincide.svh"

            initial begin : run
                wait (turn == TURN);
                case_coincide();
                end_case("coincide");
            end
        end

        if (index == 7) begin : training
            `include "frontend_tb_training.svh"

            initial begin : run
                wait (turn == TURN);
                case_training();
                end_case("training");
            end
        end

        if (index == 8) begin : reserved
            `include "frontend_tb_reserved.svh"

            initial begin : run
                wait (turn == TURN);
                case_reserved();
                end_case("reserved");
            end
        end

        if (index == 9) begin : backlog
            `include "frontend_tb_backlog.svh"

            initial begin : run
                wait (turn == TURN);
                case_backlog();
                end_case("backlog");
            end
        end

        if (index == 10) begin : random
            `include "frontend_tb_random.svh"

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
            $fatal(1, "frontend_tb: %0d failed cases", failures);
        end
        $display("PASS frontend_tb");
        $finish;
    end
endmodule
