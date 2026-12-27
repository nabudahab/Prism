`timescale 1ns/1ps
`include "pipeline_pkg.vh"

// fetch1 alone, with RESET_PC 0x104, against a cycle model of gem5's
// Fetch1::evaluate (src/cpu/minor/fetch1.cc:576-715) that keeps stream and
// prediction numbers as unbounded integers. Stubs: a line memory that answers
// each lookup after a latency the case queues or draws (0 to latency_max,
// sometimes long_latency), with data {~address, address} and line_fault for
// lines in [fault_low, fault_high); execute_branch, the fetch2 prediction,
// fetch2_can_reserve and hold_fetch driven by the bench after each falling
// edge. The bench hands the predictor numbers to fetch1 truncated to
// STREAM_W and PREDICTION_W bits.
// Every cycle the bench requires the model's line_request, line_address,
// reserve, discard and fetch_idle, and the model's line_out one cycle later.
// The model follows the module contract:
//   - redirect: a stream-changing execute branch first, else a prediction
//     whose stream equals the current one (fetch1.cc:595-618); SUSPEND
//     waits and HALT ignores predictions until the next execute redirect
//   - fetch decision: fewer than FETCH1_FETCH_LIMIT requests in flight at the
//     cycle's start, running, no hold_fetch, fetch2 can reserve
//     (fetch1.cc:648-660, 143-147); the request is for the line of the fetch
//     address, and the next one for the following line
//   - response: the oldest request, discarded when its numbers differ from
//     the current ones after this cycle's redirect (fetch1.cc:671-691,
//     754-762); a fault stops fetching until a redirect (fetch1.cc:557-567)
//   - line port: one lookup at a time in request order, address held until
//     line_hit (the module header's line-port rule)
// Because the model's numbers never wrap, a request that outlives 2^STREAM_W
// redirects must still be discarded.
// Cases, each a named block with its own DUT and fixture:
//   sequence (fetch1_tb_sequence.svh): the line rate at latency 0, the first
//     line carrying the reset PC; at latency 3 at most FETCH1_FETCH_LIMIT
//     requests are in flight
//   redirect (fetch1_tb_redirect.svh): execute redirect and prediction with
//     requests in flight, a prediction for an old stream, both in one cycle,
//     a redirect in the cycle of a hit
//   hold (fetch1_tb_hold.svh): hold_fetch and a full fetch2 stop requests;
//     fetch_idle once the requests drain
//   fault (fetch1_tb_fault.svh): a fault line, SUSPEND and HALT
//   wrap (fetch1_tb_wrap.svh): a held lookup outlives 16 execute redirects,
//     then 16 predictions, and is discarded each time
//   backlog (fetch1_tb_backlog.svh): the requests queued behind a long
//     lookup delay the target of a later redirect, one cycle each
//   random (fetch1_tb_random.svh): 20000 cycles of random redirects,
//     predictions, holds, fetch2 credit and latencies per reservation mode.
//     The direct mode alternates between advancing and held execute credits.
// The bench runs with the core's FETCH1_FETCH_LIMIT and FETCH1_LINE_BYTES.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch1_tb
module fetch1_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    localparam word_t RESET_PC = 32'h104;
    localparam int LIMIT = FETCH1_FETCH_LIMIT;
    // Cycles between lines at latency 0. A request's response comes in the next
    // cycle, and with one request in flight the one after it in the cycle
    // behind that.
    localparam int SPACING = LIMIT > 1 ? 1 : 2;

    // Each case has its own DUT and fixture. The cases run one after another,
    // and a fixture's clock runs only in its turn.
    localparam int CASES = 8;
    int turn; // position of the running case
    int failures; // failed cases

    for (genvar index = 0; index < CASES; index++) begin : cases
        localparam int TURN = index;
        localparam bit DIRECT = index == 7;

        logic clk;
        logic n_rst;
        logic line_request;
        word_t line_address;
        logic line_hit;
        logic line_fault;
        logic [LINE_BITS-1:0] line_data;
        branch_t execute_branch;
        branch_t prediction;
        logic fetch2_can_reserve;
        logic exec_can_reserve;
        logic reserve;
        logic discard;
        fetch_line_t line_out;
        logic hold_fetch;
        logic fetch_idle;

        fetch1 #(
            .RESET_PC(RESET_PC),
            .DIRECT_EXEC_RESERVE(DIRECT)
        ) dut(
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
            .prediction(prediction),
            .fetch2_can_reserve(fetch2_can_reserve),
            .exec_can_reserve(exec_can_reserve),
            .fetch2_can_reserve_if_exec(!exec_can_reserve || fetch2_can_reserve),
            .fetch2_can_reserve_if_held(!exec_can_reserve && fetch2_can_reserve),
            .fetch_ready_out(),
            .reserve(reserve),
            .discard(discard),
            .line_out(line_out),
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
                $display("FAIL fetch1_tb %s cycle %0d: %s", case_name, cycle, what);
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
                $display("PASS fetch1_tb %s", name);
            end
            if (turn == TURN) begin
                turn = TURN + 1;
            end
        endtask

        // Line memory: the oldest request waits required cycles, then hits.
        int latencies [$]; // latencies of the next lookups, queued by a case
        int latency_max; // otherwise 0..latency_max
        int long_percent; // or long_latency with this probability
        int long_latency;
        word_t fault_low; // lines in [fault_low, fault_high) fault
        word_t fault_high;
        int waited;
        int required;

        function automatic int next_latency();
            if (latencies.size() != 0) begin
                return latencies.pop_front();
            end
            if (long_percent > 0 && $urandom_range(1, 100) <= long_percent) begin
                return long_latency;
            end
            return latency_max > 0 ? $urandom_range(0, latency_max) : 0;
        endfunction

        always_comb begin : line_memory
            line_hit = line_request && waited >= required;
            line_fault = line_address >= fault_low && line_address < fault_high;
            line_data = {~line_address, line_address};
        end

        always @(posedge clk) begin : line_timer
            if (n_rst && line_request && line_hit) begin
                waited <= 0;
                required <= next_latency();
            end
            else if (n_rst && line_request) begin
                waited <= waited + 1;
            end
        end

        // Inputs from the later stages, driven after a falling edge. The full
        // numbers are what the model uses; fetch1 sees them truncated.
        int execute_stream_full;
        int execute_prediction_full;
        int predict_stream_full;
        int predict_prediction_full;

        // Model of gem5 Fetch1.
        typedef enum {
            MODEL_RUNNING,
            MODEL_WAITING,
            MODEL_HALTED
        } model_state_t;

        typedef struct {
            word_t address;
            word_t pc;
            int stream;
            int prediction;
        } model_request_t;

        model_state_t model_state;
        word_t model_address;
        int model_stream;
        int model_prediction;
        model_request_t model_requests [$];
        fetch_line_t expected_line; // line_out after the next edge

        // Logs and counters for the cases.
        typedef struct {
            int cycle;
            word_t address;
            word_t pc;
            logic fault;
        } line_entry_t;

        line_entry_t line_log [$];
        int discards;
        int reserves;
        int outstanding; // requests in flight after the last edge
        int max_outstanding;

        always @(posedge clk) begin : model
            logic exec_redirect;
            logic predict_redirect;
            logic expect_reserve;
            logic expect_discard;
            int in_flight;
            model_request_t request;
            fetch_line_t next_line;
            line_entry_t entry;

            if (n_rst) begin
                if (line_out !== expected_line) begin
                    fail($sformatf("line_out valid %b address %h pc %h stream %0d prediction %0d fault %b, expected valid %b address %h pc %h stream %0d prediction %0d fault %b",
                        line_out.valid, line_out.line_address, line_out.pc, line_out.stream, line_out.prediction,
                        line_out.access_fault, expected_line.valid, expected_line.line_address, expected_line.pc,
                        expected_line.stream, expected_line.prediction, expected_line.access_fault));
                end
                if (line_out.valid) begin
                    entry.cycle = cycle;
                    entry.address = line_out.line_address;
                    entry.pc = line_out.pc;
                    entry.fault = line_out.access_fault;
                    line_log.push_back(entry);
                end

                // Step 1: redirect.
                exec_redirect = branch_changes_stream(execute_branch.reason);
                predict_redirect = !exec_redirect && model_state != MODEL_HALTED &&
                    prediction.reason == BRANCH_PREDICTION && predict_stream_full == model_stream;
                if (exec_redirect) begin
                    model_stream = execute_stream_full;
                    model_prediction = execute_prediction_full;
                    model_address = execute_branch.target;
                    case (execute_branch.reason)
                        BRANCH_SUSPEND: begin
                            model_state = MODEL_WAITING;
                        end

                        BRANCH_HALT: begin
                            model_state = MODEL_HALTED;
                        end

                        default: begin
                            model_state = MODEL_RUNNING;
                        end
                    endcase
                end
                else if (predict_redirect) begin
                    model_stream = predict_stream_full;
                    model_prediction = predict_prediction_full;
                    model_address = prediction.target;
                    model_state = MODEL_RUNNING;
                end

                // Step 2: fetch decision on the requests in flight at the start.
                in_flight = model_requests.size();
                expect_reserve = in_flight < LIMIT && model_state == MODEL_RUNNING && !hold_fetch && fetch2_can_reserve;
                if (line_request !== (in_flight !== 0) || fetch_idle !== (in_flight === 0)) begin
                    fail($sformatf("line_request %b fetch_idle %b with %0d requests in flight", line_request, fetch_idle,
                        in_flight));
                end
                if (in_flight !== 0 && line_address !== model_requests[0].address) begin
                    fail($sformatf("line_address %h, oldest request is for %h", line_address, model_requests[0].address));
                end
                if (reserve !== expect_reserve) begin
                    fail($sformatf("reserve %b, expected %b (%0d in flight, state %s, hold %b, fetch2 credit %b)", reserve,
                        expect_reserve, in_flight, model_state.name(), hold_fetch, fetch2_can_reserve));
                end

                // Step 3: the oldest request's response.
                expect_discard = 1'b0;
                next_line = '0;
                if (in_flight != 0 && line_hit) begin
                    request = model_requests.pop_front();
                    if (request.stream != model_stream || request.prediction != model_prediction) begin
                        expect_discard = 1'b1;
                        discards++;
                    end
                    else begin
                        next_line.valid = 1'b1;
                        next_line.stream = stream_t'(request.stream);
                        next_line.prediction = prediction_t'(request.prediction);
                        next_line.line_address = request.address;
                        next_line.pc = request.pc;
                        next_line.access_fault = line_fault;
                        next_line.data = line_data;
                        if (line_fault) begin
                            model_state = MODEL_WAITING;
                        end
                    end
                end
                if (discard !== expect_discard) begin
                    fail($sformatf("discard %b, expected %b", discard, expect_discard));
                end
                if (expect_reserve) begin
                    request.address = {model_address[31:3], 3'b000};
                    request.pc = model_address;
                    request.stream = model_stream;
                    request.prediction = model_prediction;
                    model_requests.push_back(request);
                    model_address = request.address + FETCH1_LINE_BYTES;
                    reserves++;
                end
                expected_line = next_line;
                outstanding = model_requests.size();
                if (outstanding > max_outstanding) begin
                    max_outstanding = outstanding;
                end
            end
        end

        task automatic clear_inputs();
            execute_branch = '0;
            prediction = '0;
        endtask

        task automatic reset_case(input string name);
            case_name = name;
            n_rst = 1'b0;
            clear_inputs();
            fetch2_can_reserve = 1'b1;
            exec_can_reserve = 1'b0;
            hold_fetch = 1'b0;
            latencies.delete();
            latency_max = 0;
            long_percent = 0;
            long_latency = 0;
            fault_low = 32'hffff_fff8;
            fault_high = 32'hffff_fff8;
            waited = 0;
            required = 0;
            model_state = MODEL_RUNNING;
            model_address = RESET_PC;
            model_stream = 0;
            model_prediction = 0;
            model_requests.delete();
            expected_line = '0;
            line_log.delete();
            discards = 0;
            reserves = 0;
            outstanding = 0;
            max_outstanding = 0;
            repeat (2) @(negedge clk);
            n_rst = 1'b1;
        endtask

        // Runs count cycles with the current inputs, clearing the one-cycle
        // branch inputs after the first.
        task automatic idle(input int count);
            repeat (count) begin
                @(negedge clk);
                clear_inputs();
            end
        endtask

        // Drives, for the next cycle, a stream-changing execute branch with the
        // next stream number and the given prediction number.
        task automatic set_execute(input branch_reason_t reason, input word_t target, input int prediction_full);
            execute_stream_full = model_stream + 1;
            execute_prediction_full = prediction_full;
            execute_branch = '0;
            execute_branch.reason = reason;
            execute_branch.target = target;
            execute_branch.new_stream = stream_t'(execute_stream_full);
            execute_branch.new_prediction = prediction_t'(execute_prediction_full);
        endtask

        // Drives, for the next cycle, a fetch2 prediction for the stream
        // stream_full with the next prediction number.
        task automatic set_prediction(input int stream_full, input word_t target);
            predict_stream_full = stream_full;
            predict_prediction_full = model_prediction + 1;
            prediction = '0;
            prediction.reason = BRANCH_PREDICTION;
            prediction.target = target;
            prediction.new_stream = stream_t'(predict_stream_full);
            prediction.new_prediction = prediction_t'(predict_prediction_full);
            prediction.taken = 1'b1;
        endtask

        // The first line delivered at or after from_cycle.
        function automatic int first_line(input int from_cycle);
            foreach (line_log[index]) begin
                if (line_log[index].cycle >= from_cycle) begin
                    return index;
                end
            end
            return -1;
        endfunction

        // mark is the cycle the event is driven in; a line delivered in that cycle
        // comes from an earlier response.
        task automatic expect_next_line(input int mark, input word_t pc, input string what);
            int index;

            index = first_line(mark + 1);
            if (index < 0 || line_log[index].pc !== pc || line_log[index].address !== {pc[31:3], 3'b000}) begin
                fail($sformatf("%s: first line after the event has pc %h", what, index < 0 ? 32'hx : line_log[index].pc));
            end
        endtask

        if (index == 0) begin : sequential
            `include "fetch1_tb_sequence.svh"

            initial begin : run
                wait (turn == TURN);
                case_sequence();
                end_case("sequential");
            end
        end

        if (index == 1) begin : redirect
            `include "fetch1_tb_redirect.svh"

            initial begin : run
                wait (turn == TURN);
                case_redirect();
                end_case("redirect");
            end
        end

        if (index == 2) begin : hold
            `include "fetch1_tb_hold.svh"

            initial begin : run
                wait (turn == TURN);
                case_hold();
                end_case("hold");
            end
        end

        if (index == 3) begin : fault
            `include "fetch1_tb_fault.svh"

            initial begin : run
                wait (turn == TURN);
                case_fault();
                end_case("fault");
            end
        end

        if (index == 4) begin : wrap
            `include "fetch1_tb_wrap.svh"

            initial begin : run
                wait (turn == TURN);
                case_wrap();
                end_case("wrap");
            end
        end

        if (index == 5) begin : backlog
            `include "fetch1_tb_backlog.svh"

            initial begin : run
                wait (turn == TURN);
                case_backlog();
                end_case("backlog");
            end
        end

        if (index == 6 || DIRECT) begin : random
            `include "fetch1_tb_random.svh"

            initial begin : run
                wait (turn == TURN);
                case_random();
                end_case(DIRECT ? "random_direct" : "random");
            end
        end
    end

    initial begin : finish
        wait (turn == CASES);
        #1;
        if (failures != 0) begin
            $fatal(1, "fetch1_tb: %0d failed cases", failures);
        end
        $display("PASS fetch1_tb");
        $finish;
    end
endmodule
