`ifndef EXECUTE_TIMING_MODEL_SV
`define EXECUTE_TIMING_MODEL_SV
`include "pipeline_pkg.vh"

// Behavioural model of when execute issues and commits each micro-op. It
// follows gem5's Execute rules from the arriving groups and the memory
// latency alone, so its cycles do not depend on those of an execute that
// receives the same groups.
//
// WINDOW is the most micro-ops that leave the in-flight queue in a cycle and
// ANSWERS the most loads that leave with their memory answer, besides the
// wrong-path answers ahead of the first of them, which all leave. gem5's loop
// bounds neither, only the answers it commits (MEM_COMMIT_LIMIT): WINDOW =
// INFLIGHT_DEPTH and ANSWERS = LSQ_REQUESTS + LSQ_TRANSFERS stand for it.
// Where WINDOW alone holds back an answer that gem5's loop takes, an access
// enters the memory unit only if gem5's loop goes on behind that answer. An
// answer beyond ANSWERS is one the loop cannot see: it counts as missing.
//
// Each cycle takes the arriving group, runs the commit loop, issues, then
// advances the units. The model evaluates at clk's falling edge, when the
// cycle's registered inputs are stable; its outputs describe that cycle and
// hold until the next falling edge.
//
// The programs are those whose timing follows from the units alone: no
// micro-op carries a prediction, every access is a RAM load that no store
// precedes, only wrong-path FENCEs issue, and only a load reads a register, rs1,
// which no load or multiply writes. Another micro-op ends the simulation.
// n_rst is active low and sampled at the falling edge.
module execute_timing_model #(
    parameter int WINDOW = 1,
    parameter int ANSWERS = 1
) (
    input logic clk,
    input logic n_rst,
    input pipeline_pkg::uop_group_t group_in,
    input int load_latency, // cycles from a load's entry into the memory unit to its response
    output logic [core_uarch_pkg::ISSUE_LIMIT-1:0] issues, // a micro-op issues, in program order
    output riscv_pkg::word_t [core_uarch_pkg::ISSUE_LIMIT-1:0] issue_pc,
    output pipeline_pkg::stream_t [core_uarch_pkg::ISSUE_LIMIT-1:0] issue_stream,
    output logic [core_uarch_pkg::COMMIT_LIMIT-1:0] retires, // a micro-op retires, in program order
    output riscv_pkg::word_t [core_uarch_pkg::COMMIT_LIMIT-1:0] retire_pc,
    output logic enters_memory, // an access enters the memory unit
    output logic held_access, // one could, but gem5's loop ends at an answer that WINDOW holds back
    output int leaving // micro-ops that leave the in-flight queue
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    localparam int EMPTY = -1;
    localparam int OP_LAT_MOST = larger(larger(INT_OP_LAT, MUL_OP_LAT), larger(larger(DIV_OP_LAT, MISC_OP_LAT), MEM_OP_LAT));
    localparam int LSQ_CAPACITY = LSQ_REQUESTS + LSQ_TRANSFERS;

    typedef struct {
        int number; // of the micro-op, in issue order
        uop_t uop;
        int issue_cycle;
        int wait_for; // an access enters once no micro-op up to this number is in flight; EMPTY for none
        logic in_memory; // the access entered the memory unit
        int response_cycle; // of that access
    } in_flight_t;

    int now;
    int issued_total;
    stream_t stream;
    uop_t waiting [$]; // the input buffer, oldest first
    in_flight_t in_flight [$]; // oldest first
    int pipe [FU_COUNT][OP_LAT_MOST]; // number in each slot of a unit; slot fu_op_lat - 1 is the front
    int insert_wait [FU_COUNT]; // cycles until the unit's issue latency has passed
    logic leaves_front [FU_COUNT]; // commit completes the unit's front in this cycle
    int enters [FU_COUNT]; // number issued to the unit in this cycle
    logic changes_stream; // in this cycle

    function automatic int front_slot(input int unit);
        return fu_op_lat(fu_class_of(unit)) - 1;
    endfunction

    // The unit whose front holds the micro-op; EMPTY for none.
    function automatic int fronts_unit(input int number);
        for (int unit = 0; unit < FU_COUNT; unit++) begin
            if (pipe[unit][front_slot(unit)] == number) begin
                return unit;
            end
        end
        return EMPTY;
    endfunction

    // With both operands zero.
    function automatic logic redirects(input uop_t uop);
        return uop.serialize_after || uop.kind == KIND_JAL || (uop.kind == KIND_BRANCH &&
            (uop.condition == CONDITION_EQ || uop.condition == CONDITION_GE || uop.condition == CONDITION_GEU));
    endfunction

    task automatic take_group();
        for (int lane = 0; lane < EXECUTE_INPUT_WIDTH; lane++) begin
            if (group_in[lane].valid) begin
                if ((group_in[lane].read_rs1 && group_in[lane].kind != KIND_LOAD) || group_in[lane].read_rs2 ||
                        group_in[lane].predicted_taken || !(group_in[lane].kind inside {KIND_ALU, KIND_BRANCH, KIND_JAL,
                        KIND_MUL, KIND_DIV, KIND_LOAD, KIND_CSR, KIND_FENCE})) begin
                    $fatal(1, "execute_timing_model: the micro-op at %h is outside the model", group_in[lane].pc);
                end
                waiting.push_back(group_in[lane]);
            end
        end
    endtask

    // In the loop's current iteration: the place in the in-flight queue of the
    // access at the memory unit's front, if it can enter the memory unit (gem5
    // executeMemRefInst from commit); EMPTY for none.
    function automatic int entering(input int accesses);
        int front;

        front = pipe[FU_MEM_INDEX][front_slot(FU_MEM_INDEX)];
        for (int i = 0; i < in_flight.size(); i++) begin
            if (front != EMPTY && accesses < LSQ_CAPACITY && in_flight[i].number == front && !in_flight[i].in_memory &&
                    in_flight[i].uop.stream == stream && in_flight[i].wait_for < in_flight[0].number) begin
                return i;
            end
        end
        return EMPTY;
    endfunction

    task automatic issue_access_early(input int accesses);
        int place;

        place = entering(accesses);
        if (place != EMPTY && !enters_memory) begin
            in_flight[place].in_memory = 1'b1;
            in_flight[place].response_cycle = now + load_latency;
            leaves_front[FU_MEM_INDEX] = 1'b1;
            enters_memory = 1'b1;
        end
    endtask

    task automatic commit();
        int records;
        int accesses; // in the memory unit at the start of the cycle
        int answers; // taken in this cycle
        int committed_answers;
        logic ended;

        records = 0;
        accesses = 0;
        answers = 0;
        committed_answers = 0;
        for (int i = 0; i < in_flight.size(); i++) begin
            accesses += int'(in_flight[i].in_memory);
        end
        // Commit does not run while the head waits in the memory unit.
        ended = in_flight.size() > 0 && in_flight[0].in_memory && now < in_flight[0].response_cycle;
        while (!ended && in_flight.size() > 0) begin
            logic wrong;
            logic left;
            int unit;

            wrong = in_flight[0].uop.stream != stream;
            left = 1'b0;
            // The memory unit shows execute one answer a cycle behind the
            // wrong-path answers it drops. At a head whose answer is beyond ANSWERS the loop therefore goes on as if there
            // were none: it lets an access enter and ends. The head and the
            // micro-ops behind it leave in a later cycle than in gem5's loop.
            // An access can enter in an earlier one: in this cycle, if the
            // hidden answer would have ended gem5's loop, or while the
            // micro-ops left over keep commit running and gem5's head already
            // waits in the memory unit. WINDOW has the second effect too.
            if (in_flight[0].in_memory && now >= in_flight[0].response_cycle && committed_answers < MEM_COMMIT_LIMIT &&
                    answers < ANSWERS) begin
                left = leaving < WINDOW;
                if (!(wrong && answers == 0)) begin
                    answers++;
                end
                committed_answers += int'(!wrong);
                if (!left) begin
                    if (wrong || records + 1 < COMMIT_LIMIT) begin
                        issue_access_early(accesses);
                    end
                    else begin
                        held_access = !enters_memory && entering(accesses) != EMPTY;
                    end
                end
            end
            else begin
                issue_access_early(accesses);
                unit = fronts_unit(in_flight[0].number);
                if (leaving < WINDOW && !in_flight[0].in_memory && (in_flight[0].uop.no_cost || unit != EMPTY)) begin
                    left = 1'b1;
                    if (unit != EMPTY) begin
                        leaves_front[unit] = 1'b1;
                    end
                end
            end
            ended = !left;
            if (left) begin
                if (!wrong) begin
                    if (in_flight[0].uop.kind == KIND_FENCE) begin
                        $fatal(1, "execute_timing_model: the FENCE at %h commits", in_flight[0].uop.pc);
                    end
                    retires[records] = 1'b1;
                    retire_pc[records] = in_flight[0].uop.pc;
                    records++;
                    changes_stream = redirects(in_flight[0].uop);
                    ended = changes_stream || records == COMMIT_LIMIT;
                end
                leaving++;
                void'(in_flight.pop_front());
            end
        end
        if (changes_stream) begin
            stream = stream + 1'b1;
        end
    endtask

    // The youngest micro-op in flight that writes the register; EMPTY for none.
    function automatic int writer_place(input regidx_t register);
        int place;

        place = EMPTY;
        for (int i = 0; i < in_flight.size(); i++) begin
            if (in_flight[i].uop.write_rd && in_flight[i].uop.rd == register) begin
                place = i;
            end
        end
        return place;
    endfunction

    // In order, each micro-op into the first free unit of its class. A load
    // whose base a micro-op in flight writes also waits for the cycle in which
    // the scoreboard has that result reach the memory unit in time. A
    // stream change leaves only older streams in the input buffer.
    task automatic issue();
        int count;
        int accesses;
        logic ended;

        count = 0;
        accesses = 0;
        ended = 1'b0;
        if (changes_stream) begin
            waiting.delete();
        end
        while (!ended && waiting.size() > 0 && count < ISSUE_LIMIT) begin
            uop_t uop;
            int unit;
            int writer;
            logic early; // before the scoreboard lets the load issue

            uop = waiting[0];
            unit = EMPTY;
            writer = uop.read_rs1 ? writer_place(uop.rs1) : EMPTY;
            early = 1'b0;
            if (writer != EMPTY) begin
                early = now + MEM_SRC_LAT < in_flight[writer].issue_cycle + fu_return_lat(in_flight[writer].uop.fu_class);
                if (!(in_flight[writer].uop.kind inside {KIND_ALU, KIND_DIV})) begin
                    $fatal(1, "execute_timing_model: the load at %h takes its base from a micro-op outside the model",
                        uop.pc);
                end
            end
            for (int candidate = FU_COUNT - 1; candidate >= 0; candidate--) begin
                if (fu_class_of(candidate) == uop.fu_class && enters[candidate] == EMPTY && insert_wait[candidate] == 0 &&
                        (pipe[candidate][front_slot(candidate)] == EMPTY || leaves_front[candidate])) begin
                    unit = candidate;
                end
            end
            if (uop.stream != stream) begin
                void'(waiting.pop_front());
            end
            else if (in_flight.size() == INFLIGHT_DEPTH || (!uop.no_cost && unit == EMPTY) || early) begin
                ended = 1'b1;
            end
            else begin
                in_flight_t entry;

                entry.number = issued_total;
                entry.uop = uop;
                entry.issue_cycle = now;
                entry.wait_for = writer != EMPTY ? in_flight[writer].number : EMPTY;
                entry.in_memory = 1'b0;
                entry.response_cycle = 0;
                for (int i = 0; i < in_flight.size(); i++) begin
                    if (in_flight[i].uop.kind == KIND_FENCE) begin
                        entry.wait_for = larger(entry.wait_for, in_flight[i].number);
                    end
                end
                if (!uop.no_cost) begin
                    enters[unit] = issued_total;
                end
                in_flight.push_back(entry);
                void'(waiting.pop_front());
                issues[count] = 1'b1;
                issue_pc[count] = uop.pc;
                issue_stream[count] = uop.stream;
                issued_total++;
                count++;
                accesses += int'(uop.kind == KIND_LOAD);
                ended = accesses == MEM_ISSUE_LIMIT;
            end
        end
    endtask

    // A unit whose front stays keeps every slot and does not count the cycle
    // toward its issue latency.
    task automatic advance();
        for (int unit = 0; unit < FU_COUNT; unit++) begin
            if (pipe[unit][front_slot(unit)] == EMPTY || leaves_front[unit]) begin
                for (int slot = front_slot(unit); slot > 0; slot--) begin
                    pipe[unit][slot] = pipe[unit][slot - 1];
                end
                pipe[unit][0] = enters[unit];
                if (enters[unit] != EMPTY) begin
                    insert_wait[unit] = fu_issue_lat(fu_class_of(unit)) - 1;
                end
                else if (insert_wait[unit] > 0) begin
                    insert_wait[unit]--;
                end
            end
        end
    endtask

    always @(negedge clk) begin
        issues = '0;
        issue_pc = '0;
        issue_stream = '0;
        retires = '0;
        retire_pc = '0;
        enters_memory = 1'b0;
        held_access = 1'b0;
        leaving = 0;
        changes_stream = 1'b0;
        for (int unit = 0; unit < FU_COUNT; unit++) begin
            leaves_front[unit] = 1'b0;
            enters[unit] = EMPTY;
        end
        if (!n_rst) begin
            now = 0;
            issued_total = 0;
            stream = '0;
            waiting.delete();
            in_flight.delete();
            for (int unit = 0; unit < FU_COUNT; unit++) begin
                insert_wait[unit] = 0;
                for (int slot = 0; slot < OP_LAT_MOST; slot++) begin
                    pipe[unit][slot] = EMPTY;
                end
            end
        end
        else begin
            take_group();
            commit();
            issue();
            advance();
            now++;
        end
    end
endmodule
`endif // EXECUTE_TIMING_MODEL_SV
