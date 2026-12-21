`ifndef FETCH1
`define FETCH1
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "pipeline_pkg.vh"

// gem5 Fetch1 (src/cpu/minor/fetch1.cc) with a one-cycle instruction-cache
// hit. Each cycle, in gem5's order:
// 1. A stream-changing execute branch redirects fetch; otherwise a fetch2
//    prediction whose stream equals the current one does. The redirect
//    adopts the branch's stream and prediction numbers, sets the fetch
//    address to its target and resumes fetching, except that BRANCH_SUSPEND
//    and BRANCH_HALT stop it until the next stream-changing execute branch.
//    A prediction is ignored while halted.
// 2. Fetch decision: with fewer than FETCH1_FETCH_LIMIT requests in flight
//    at the cycle's start, fetching enabled, hold_fetch low and a slot free
//    in fetch2's input buffer (fetch2_can_reserve, after fetch2's own pops
//    this cycle), request the FETCH1_LINE_BYTES line holding the fetch
//    address and reserve that slot (reserve). The next request is for the
//    following line. With DIRECT_EXEC_RESERVE, exec_can_reserve selects
//    between fetch2's credits for an advancing or a held execute stage.
// 3. Response: when the oldest request hits, pop it. A request decided
//    before a redirect (step 1 of this or an earlier cycle) is dropped and
//    frees its fetch2 slot (discard); otherwise it becomes line_out for
//    fetch2 in the next cycle. A faulting line stops fetching until the next
//    redirect. Every redirect changes the stream or prediction number, so
//    this is gem5's number comparison, and a request held across many
//    redirects stays stale when the numbers wrap.
//
// Line port: requests are looked up in order, one at a time; the oldest one not
// yet answered drives line_request and line_address from registers and holds
// them until line_hit or line_deferred. A request decided in cycle c is looked
// up from c+1, so a hit in c+1 reaches fetch2 in c+2, as gem5 with a one-cycle
// hit. A deferred request gets its line on line_complete, in lookup order,
// while the requests behind it are looked up. A line that arrives behind an
// older request waits in its request.
//
// n_rst is asynchronous and active low; fetching then starts at RESET_PC
// with no request in flight.
module fetch1 #(
    parameter riscv_pkg::word_t RESET_PC = 32'h0,
    parameter bit DIRECT_EXEC_RESERVE = 1'b0
) (
    input  logic clk,
    input  logic n_rst,
    output logic line_request,
    output riscv_pkg::word_t line_address, // multiple of FETCH1_LINE_BYTES
    input  logic line_hit,
    input  logic line_fault, // with line_hit
    input  logic [pipeline_pkg::LINE_BITS-1:0] line_data, // meaningful with line_hit
    input  logic line_deferred, // the lookup completes later
    input  logic line_complete, // the oldest deferred one does
    input  logic line_complete_fault,
    input  logic [pipeline_pkg::LINE_BITS-1:0] line_complete_data,
    input  pipeline_pkg::branch_t execute_branch, // after BRANCH_DELAY registers
    input  pipeline_pkg::branch_t prediction, // fetch2's registered prediction, BRANCH_NONE when absent
    input  logic fetch2_can_reserve,
    input  logic exec_can_reserve,
    input  logic fetch2_can_reserve_if_exec,
    input  logic fetch2_can_reserve_if_held,
    output logic fetch_ready_out,
    output logic reserve,
    output logic discard,
    output pipeline_pkg::fetch_line_t line_out, // registered, valid for one cycle
    input  logic hold_fetch,
    output logic fetch_idle
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    localparam int LIMIT = FETCH1_FETCH_LIMIT;
    localparam int COUNT_W = $clog2(LIMIT + 1);

    if (FETCH1_LINE_BYTES != 8) begin : invalid_line
        $fatal(1, "FETCH1_LINE_BYTES (%0d) must be 8, one instruction-cache beat", FETCH1_LINE_BYTES);
    end
    if (!in_range(LIMIT, 1, COUNT_MOST)) begin : invalid_limit
        $fatal(1, "FETCH1_FETCH_LIMIT (%0d) must be from 1 to %0d", LIMIT, COUNT_MOST);
    end

    // gem5 Fetch1ThreadInfo::state: RUNNING fetches; WAITING (gem5
    // FetchWaitingForPC) after a fault or a suspend; HALTED after a halt.
    typedef enum logic [1:0] {
        FETCH_RUNNING,
        FETCH_WAITING,
        FETCH_HALTED
    } fetch_state_t;

    typedef struct packed {
        word_t address; // line address
        word_t pc; // fetch address at request time: the target after a redirect
        stream_t stream;
        prediction_t prediction;
        logic stale; // a redirect came after the request was decided
        logic sent; // it has left the line port
        logic done; // its line or fault is here
        logic fault;
        logic [LINE_BITS-1:0] data;
    } request_t;

    fetch_state_t state;
    word_t fetch_address; // gem5 fetchAddr
    stream_t stream;
    prediction_t prediction_number;
    // Requests in flight in age order. The sent ones are the oldest.
    request_t [LIMIT-1:0] requests;
    logic [COUNT_W-1:0] request_count;

    // Step 1: redirect.
    logic execute_redirect;
    logic prediction_redirect;
    logic any_redirect;
    fetch_state_t redirected_state;
    word_t redirected_address;
    stream_t redirected_stream;
    prediction_t redirected_prediction;

    assign execute_redirect = branch_changes_stream(execute_branch.reason);
    assign prediction_redirect = !execute_redirect && state != FETCH_HALTED &&
        prediction.reason == BRANCH_PREDICTION && prediction.new_stream == stream;
    assign any_redirect = execute_redirect || prediction_redirect;

    always_comb begin : redirect
        redirected_state = state;
        redirected_address = fetch_address;
        redirected_stream = stream;
        redirected_prediction = prediction_number;
        if (execute_redirect) begin
            redirected_address = execute_branch.target;
            redirected_stream = execute_branch.new_stream;
            redirected_prediction = execute_branch.new_prediction;
            case (execute_branch.reason)
                BRANCH_SUSPEND: begin
                    redirected_state = FETCH_WAITING;
                end

                BRANCH_HALT: begin
                    redirected_state = FETCH_HALTED;
                end

                default: begin
                    redirected_state = FETCH_RUNNING;
                end
            endcase
        end
        else if (prediction_redirect) begin
            redirected_address = prediction.target;
            redirected_stream = prediction.new_stream;
            redirected_prediction = prediction.new_prediction;
            redirected_state = FETCH_RUNNING;
        end
    end

    // Step 2: fetch decision on the in-flight count at the cycle's start.
    // fetch2_can_reserve arrives late in the cycle and only gates fetch_ready.
    logic fetch_ready; // every condition but fetch2's slot
    logic res_if_exec;
    logic res_if_held;
    request_t new_request;
    word_t next_fetch_addr_res;
    word_t next_fetch_addr_if_exec;
    word_t next_fetch_addr_if_held;

    assign fetch_ready = request_count < COUNT_W'(LIMIT) && redirected_state == FETCH_RUNNING && !hold_fetch;
    assign fetch_ready_out = fetch_ready;
    assign res_if_exec = fetch_ready && fetch2_can_reserve_if_exec;
    assign res_if_held = fetch_ready && fetch2_can_reserve_if_held;
    assign reserve = DIRECT_EXEC_RESERVE ? (exec_can_reserve ? res_if_exec : res_if_held) :
        (fetch_ready && fetch2_can_reserve);
    assign new_request = '{address: {redirected_address[31:3], 3'b000}, pc: redirected_address,
        stream: redirected_stream, prediction: redirected_prediction, stale: 1'b0, sent: 1'b0, done: 1'b0,
        fault: 1'b0, data: '0};
    assign next_fetch_addr_res = new_request.address + FETCH1_LINE_BYTES;
    assign next_fetch_addr_if_exec = res_if_exec ? next_fetch_addr_res : redirected_address;
    assign next_fetch_addr_if_held = res_if_held ? next_fetch_addr_res : redirected_address;

    // Step 3: response from the oldest request.
    logic response;
    logic stale;
    logic [LIMIT-1:0] live;
    logic [LIMIT-1:0] looked_up; // one-hot or zero: the request on the line port
    logic [LIMIT-1:0] completing; // the oldest deferred request, one-hot or zero
    logic response_fault;
    logic [LINE_BITS-1:0] response_data;

    always_comb begin : select_requests
        looked_up = '0;
        completing = '0;
        line_address = requests[0].address;
        for (int index = LIMIT - 1; index >= 0; index--) begin
            live[index] = COUNT_W'(index) < request_count;
            if (live[index] && !requests[index].sent) begin
                looked_up = LIMIT'(1) << index;
                line_address = requests[index].address;
            end

            if (live[index] && requests[index].sent && !requests[index].done) begin
                completing = LIMIT'(1) << index;
            end
        end
    end

    assign line_request = looked_up != '0;
    assign fetch_idle = request_count == '0;
    assign response = (live[0] && requests[0].done) || (completing[0] && line_complete) ||
        (looked_up[0] && line_hit);
    assign response_fault = requests[0].done ? requests[0].fault : completing[0] ? line_complete_fault : line_fault;
    assign response_data = requests[0].done ? requests[0].data : completing[0] ? line_complete_data : line_data;
    assign stale = requests[0].stale || any_redirect;
    assign discard = response && stale;

    always_ff @(posedge clk, negedge n_rst) begin : fetch_state
        if (!n_rst) begin
            state <= FETCH_RUNNING;
            fetch_address <= RESET_PC;
            stream <= '0;
            prediction_number <= '0;
        end
        else begin
            state <= redirected_state;
            fetch_address <= DIRECT_EXEC_RESERVE ?
                (exec_can_reserve ? next_fetch_addr_if_exec : next_fetch_addr_if_held) :
                (reserve ? next_fetch_addr_res : redirected_address);
            stream <= redirected_stream;
            prediction_number <= redirected_prediction;
            if (response && !stale && response_fault) begin
                state <= FETCH_WAITING;
            end
        end
    end

    // Only the first request_count slots are live. Load the first free slot
    // without waiting for Fetch2 credit. If credit is denied, the count
    // excludes that slot and the next candidate overwrites it.
    logic [COUNT_W-1:0] remaining;
    request_t [LIMIT-1:0] answered_requests; // with this cycle's answers
    request_t [LIMIT-1:0] next_requests;
    logic [COUNT_W-1:0] count_if_exec;
    logic [COUNT_W-1:0] count_if_held;

    always_comb begin
        remaining = request_count - COUNT_W'(response);
        answered_requests = requests;
        for (int index = 0; index < LIMIT; index++) begin
            if (looked_up[index]) begin
                answered_requests[index].sent = line_hit || line_deferred;
                answered_requests[index].done = line_hit;
                answered_requests[index].fault = line_fault;
                answered_requests[index].data = line_data;
            end
            else if (completing[index]) begin
                answered_requests[index].done = line_complete;
                answered_requests[index].fault = line_complete_fault;
                answered_requests[index].data = line_complete_data;
            end
        end

        next_requests = answered_requests;
        if (response) begin
            for (int index = 0; index < LIMIT - 1; index++) begin
                next_requests[index] = answered_requests[index + 1];
            end
        end
        for (int index = 0; index < LIMIT; index++) begin
            if (remaining == COUNT_W'(index)) begin
                next_requests[index] = new_request;
            end
            else if (any_redirect) begin
                // A redirect invalidates older requests, including a shifted head.
                next_requests[index].stale = 1'b1;
            end
        end
        count_if_exec = res_if_exec ? remaining + 1'b1 : remaining;
        count_if_held = res_if_held ? remaining + 1'b1 : remaining;
    end

    always_ff @(posedge clk, negedge n_rst) begin : request_queue
        if (!n_rst) begin
            requests <= '0;
            request_count <= '0;
        end
        else begin
            requests <= next_requests;
            if (DIRECT_EXEC_RESERVE) begin
                request_count <= exec_can_reserve ? count_if_exec : count_if_held;
            end
            else begin
                request_count <= reserve ? remaining + 1'b1 : remaining;
            end
        end
    end

    always_ff @(posedge clk, negedge n_rst) begin : forward_line
        if (!n_rst) begin
            line_out <= '0;
        end
        else begin
            line_out <= '0;
            if (response && !stale) begin
                line_out.valid <= 1'b1;
                line_out.stream <= requests[0].stream;
                line_out.prediction <= requests[0].prediction;
                line_out.line_address <= requests[0].address;
                line_out.pc <= requests[0].pc;
                line_out.access_fault <= response_fault;
                line_out.data <= response_data;
            end
        end
    end
endmodule
`endif // FETCH1
