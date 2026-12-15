// window case of execute_tb: the cycle of every issue, of every access's entry
// into the memory unit and of every commit around a redirect whose wrong path
// still holds functional units, the memory unit or the in-flight queue when
// the target arrives. Two bounds of execute change what happens behind a wrong
// path, where gem5's commit loop has neither: at most COMMIT_LANES micro-ops
// leave the in-flight queue in a cycle, and at most one of them with a memory
// answer. execute_timing_model describes both effects.
//
// Sweep: for lead = 1 a RAM load, whose response holds the commit of the
// branch; then a taken branch without a prediction, beside it a DIV or a RAM
// load that holds the head of the wrong path, fences FENCEs, which occupy no
// unit, and a tail of micro-ops that do:
//   tail 0: none; 1: a MUL; 2: two ADDIs; 3: a load, two ADDIs, a MUL and a
//     load. Behind a DIV and without FENCEs, tail 3 is a wrong path that occupies
//     every unit's front and the memory unit's response at once.
// Then, out of the wrong path's reach, one target: an ADDI, a CSR read, a MUL
// or a load. No micro-op of the sweep reads a register, and without M none is a
// DIV or a MUL. The D-cache takes 4 cycles, or enough for a wrong-path load to
// outlast the target's way through the front end.
//
// Load pairs, with M: the wrong path is CSR reads, which occupy no unit, then
// a DIV and removed - 1 micro-ops behind it, the last loads of them loads and
// the others CSR reads. The target is records ADDIs and two loads. Answers
// wait behind the DIV. With waits, the second target load takes its base from
// the last ADDI, or for records = 0 from the last ADDI or DIV of the wrong path,
// so it can enter the memory unit only once that one has left. Two meetings
// are counted:
//   behind the lanes: the first target load's answer makes the cycle's
//     COMMIT_LIMIT-th record in gem5's loop, but lies just behind the window.
//     The second load still stays at the memory unit's front.
//   behind an answer: a wrong-path answer takes the cycle in which gem5's
//     loop takes the target's too.
// Checked in every cycle: the micro-ops that issue, by pc and stream, the
// entries into the memory unit and the micro-ops that commit are the ones
// execute_timing_model gives for the bounds of execute. The case reports how
// many programs commit a target later than gem5's loop does, and how many
// commit one earlier, each target compared with the same one in gem5's loop.
// Three further programs must commit their last load a known number of cycles
// before gem5's loop does. In each, a DIV at the head of the wrong path leaves
// in cycle x:
//   two answers: the load pair with one load behind the DIV and a second target
//     load that waits. In x, gem5's loop takes the answers of the wrong-path
//     load and of the first target load, whose record is the COMMIT_LIMIT-th.
//     The loop ends, and the second load enters the memory unit at x+1. Execute
//     takes the first answer, does not see the other and lets the second load
//     enter at x.
//   two discarded answers: two loads behind the DIV, then two target loads. The
//     first one enters at x, and the second one can at x+1. gem5's loop empties
//     the wrong path in x, and its head then waits in the memory unit, which
//     keeps commit from running until the first target load answers. Execute
//     takes the second discarded answer at x+1 and lets the second target load
//     enter in that cycle.
//   eight loads: the same with eight target loads of two cycles. With
//     COMMIT_LIMIT 2 each answer lets the next load enter, so execute, which
//     has two loads in the memory unit, commits one load a cycle, and gem5's
//     loop, which has one there, one every two cycles. With COMMIT_LIMIT 1 the
//     first commit ends the cycle's loop, and the lead does not grow.
// With the supplied timing and COMMIT_LIMIT 2 the target's commit is also
// checked in three programs. The first two have a DIV as the holder and three
// FENCEs; t is the cycle the branch issues:
//   multiplier front: no lead, a wrong-path MUL and a target MUL. gem5 removes
//     the five wrong-path micro-ops at t+9, in which the target issues, and
//     commits it at t+12. Four lanes leave the wrong MUL at the multiplier's
//     front until t+10, and the target commits at t+13.
//   integer fronts: the lead load issues at t-1 and holds the branch until t+4;
//     two wrong-path ADDIs and a target ADDI, with the same cycles.
//   every front and an answer, from t, the cycle a DIV issues: the DIV and a
//     load [0] of 15 cycles; the branch and a wrong-path load [7], which answers
//     at t+23; two wrong-path ADDIs, one for each integer unit, a DIV, a MUL
//     and a load [8], which waits at the memory unit's front for its base, the
//     first ADDI's result. The branch commits behind the first load at t+16
//     and a CSR read arrives at t+21. At t+23 gem5 removes the six wrong-path
//     micro-ops, five from their units' fronts and one with its answer, and
//     commits the CSR read, which needs neither. Six lanes or fewer commit it
//     at t+24.
// The sweep must hold a program whose target commits when gem5's loop commits
// it and, if a wrong path of COMMIT_LANES micro-ops can be in flight, one whose
// target commits later because of the window.
// Run: make sim source/core_tiles/minor/core.toml BENCH=execute_tb
localparam int WINDOW_TARGET = 20; // of the branch, in micro-ops
localparam int WINDOW_TAILS = 4;
localparam int WINDOW_TARGETS = 4;
localparam int WINDOW_LONGEST = 10; // FENCEs of the longest wrong path
localparam int WINDOW_FENCES [7] = '{0, 1, 2, 3, 4, 6, WINDOW_LONGEST};
// Wrong-path micro-ops in flight behind a lead load of the longer latency: the
// holder and its FENCEs, as many as fit beside that load and the branch.
localparam int WINDOW_HELD = WINDOW_LONGEST + 1 < INFLIGHT_DEPTH - 2 ? WINDOW_LONGEST + 1 : INFLIGHT_DEPTH - 2;

logic window_running = 1'b0;
logic window_matches; // in this program, so far
string window_name; // the running program
word_t window_last; // pc of its last target
int gem5_commit [word_t]; // cycle in which gem5's loop commits each pc
int answer_commit [word_t]; // the same with one memory answer a cycle and no window
int gem5_leaving; // the most micro-ops gem5's loop removes in a cycle
int held_accesses; // cycles in which execute_timing_model holds an access behind an answer that stays behind the window

execute_timing_model #(
    .WINDOW(COMMIT_LANES),
    .ANSWERS(1)
) window_timing (
    .clk(clk),
    .n_rst(n_rst && window_running),
    .group_in(group_in),
    .load_latency(mem_latency),
    .issues(),
    .issue_pc(),
    .issue_stream(),
    .retires(),
    .retire_pc(),
    .enters_memory(),
    .held_access(),
    .leaving()
);

execute_timing_model #(
    .WINDOW(INFLIGHT_DEPTH),
    .ANSWERS(1)
) answer_timing (
    .clk(clk),
    .n_rst(n_rst && window_running),
    .group_in(group_in),
    .load_latency(mem_latency),
    .issues(),
    .issue_pc(),
    .issue_stream(),
    .retires(),
    .retire_pc(),
    .enters_memory(),
    .held_access(),
    .leaving()
);

execute_timing_model #(
    .WINDOW(INFLIGHT_DEPTH),
    .ANSWERS(LSQ_CAPACITY)
) gem5_timing (
    .clk(clk),
    .n_rst(n_rst && window_running),
    .group_in(group_in),
    .load_latency(mem_latency),
    .issues(),
    .issue_pc(),
    .issue_stream(),
    .retires(),
    .retire_pc(),
    .enters_memory(),
    .held_access(),
    .leaving()
);

// The first difference of each program is reported; those behind it follow
// from it.
always @(posedge clk) begin
    if (n_rst && checking && window_running) begin
        for (int j = 0; j < ISSUE_LIMIT; j++) begin
            if (window_matches && (dut.issued[j] !== window_timing.issues[j] || (dut.issued[j] &&
                    (dut.candidate[j].pc !== window_timing.issue_pc[j] ||
                    dut.candidate[j].stream !== window_timing.issue_stream[j])))) begin
                $error("execute_tb: %s: cycle %0d issue %0d: %0d pc %h stream %0d, expected %0d pc %h stream %0d", window_name,
                    cycle, j, dut.issued[j], dut.candidate[j].pc, dut.candidate[j].stream, window_timing.issues[j],
                    window_timing.issue_pc[j], window_timing.issue_stream[j]);
                errors++;
                window_matches = 1'b0;
            end
        end
        if (window_matches && (memory_request.valid && memory_request_ready) !== window_timing.enters_memory) begin
            $error("execute_tb: %s: cycle %0d: an access enters the memory unit: %0d, expected %0d", window_name, cycle,
                memory_request.valid && memory_request_ready, window_timing.enters_memory);
            errors++;
            window_matches = 1'b0;
        end
        for (int slot = 0; slot < COMMIT_LIMIT; slot++) begin
            if (window_matches && (commits[slot].valid !== window_timing.retires[slot] ||
                    (commits[slot].valid && commits[slot].pc !== window_timing.retire_pc[slot]))) begin
                $error("execute_tb: %s: cycle %0d commit %0d: %0d pc %h, expected %0d pc %h", window_name, cycle, slot,
                    commits[slot].valid, commits[slot].pc, window_timing.retires[slot], window_timing.retire_pc[slot]);
                errors++;
                window_matches = 1'b0;
            end
            if (gem5_timing.retires[slot]) begin
                gem5_commit[gem5_timing.retire_pc[slot]] = cycle;
            end
            if (answer_timing.retires[slot]) begin
                answer_commit[answer_timing.retire_pc[slot]] = cycle;
            end
        end
        if (gem5_timing.leaving > gem5_leaving) begin
            gem5_leaving = gem5_timing.leaving;
        end
        held_accesses += int'(window_timing.held_access);
    end
end

function automatic uop_t window_load(input int index);
    return load(ACCESS_WORD, 1'b0, 1 + index, 0, word_t'(16 + 4 * index));
endfunction

function automatic uop_t window_target(input int target);
    case (target)
        0: begin
            return alu_ri(ALU_ADD, 2, 0, 32'd5);
        end

        1: begin
            return csr(CSR_SET, 2, ADDRESS_MSCRATCH, 0);
        end

        2: begin
            return multiply(MUL_LOW, 2, 0, 0);
        end

        default: begin
            return window_load(1);
        end
    endcase
endfunction

task automatic window_place(input uop_t ops [$], input word_t target_pc, input uop_t targets [$]);
    clear_program();
    foreach (ops[i]) begin
        place(pc_at(i), ops[i]);
    end
    foreach (targets[i]) begin
        place(target_pc + word_t'(4 * i), targets[i]);
    end
endtask

int window_programs [2]; // [1]: with FENCEs or CSR reads on the wrong path
int window_delayed [2]; // programs that commit a target later than gem5's loop, also with one answer a cycle
int answers_delayed [2]; // programs in which one answer a cycle, without the window, delays a target
int window_advanced [2]; // programs that commit a target earlier than gem5's loop
int window_most_late; // in cycles
int window_most_early;

// Runs the placed program and compares the commit of each target with that of
// the same target in gem5's loop, and in that loop with one memory answer a
// cycle.
task automatic window_run(input string name, input word_t target_pc, input int targets, input logic unitless);
    word_t pc;
    logic window_delays;
    logic answers_delay;
    logic advances;

    gem5_commit.delete();
    answer_commit.delete();
    window_matches = 1'b1;
    window_name = name;
    window_last = target_pc + word_t'(4 * (targets - 1));
    start_program();
    run_until(target_pc + word_t'(4 * targets), name, 1'b0);
    window_delays = 1'b0;
    answers_delay = 1'b0;
    advances = 1'b0;
    for (int i = 0; i < targets; i++) begin
        pc = target_pc + word_t'(4 * i);
        if (gem5_commit.exists(pc) == 0 || answer_commit.exists(pc) == 0 || commit_cycle.exists(pc) == 0) begin
            $error("execute_tb: %s: target %0d never commits", name, i);
            errors++;
        end
        else begin
            window_delays |= commit_cycle[pc] > larger(answer_commit[pc], gem5_commit[pc]);
            answers_delay |= answer_commit[pc] > gem5_commit[pc];
            advances |= commit_cycle[pc] < gem5_commit[pc];
            window_most_late = larger(window_most_late, commit_cycle[pc] - gem5_commit[pc]);
            window_most_early = larger(window_most_early, gem5_commit[pc] - commit_cycle[pc]);
        end
    end
    window_programs[unitless]++;
    window_delayed[unitless] += int'(window_delays);
    answers_delayed[unitless] += int'(answers_delay);
    window_advanced[unitless] += int'(advances);
endtask

// The last target of the program that just ran commits cycles before gem5's
// loop commits it.
task automatic expect_earlier(input string name, input int cycles);
    int earlier;

    earlier = gem5_commit[window_last] - commit_cycle[window_last];
    $display("execute_tb: %s: the last load commits %0d cycles before gem5's loop commits it", name, earlier);
    if (earlier != cycles) begin
        $error("execute_tb: %s: the last load commits %0d cycles before gem5's loop commits it, expected %0d", name,
            earlier, cycles);
        errors++;
    end
endtask

task automatic window_program(input string name, input int lead, input logic divides, input int fences,
        input int tail, input int target, input int latency);
    uop_t ops [$];
    uop_t targets [$];
    word_t target_pc;

    ops = {};
    if (lead != 0) begin
        ops.push_back(window_load(0));
    end
    ops.push_back(cond_branch(CONDITION_EQ, 0, 0, word_t'(4 * WINDOW_TARGET)));
    ops.push_back(divides ? divide(DIV_UNSIGNED, 5, 0, 0) : window_load(2));
    for (int i = 0; i < fences; i++) begin
        ops.push_back(no_cost(KIND_FENCE));
    end
    if (tail == 3) begin
        ops.push_back(window_load(3));
    end
    if (tail >= 2) begin
        ops.push_back(alu_ri(ALU_ADD, 7, 0, 32'd1));
        ops.push_back(alu_ri(ALU_ADD, 8, 0, 32'd2));
    end
    if (M_EXTENSION && (tail == 1 || tail == 3)) begin
        ops.push_back(multiply(MUL_LOW, 6, 0, 0));
    end
    if (tail == 3) begin
        ops.push_back(window_load(4));
    end
    targets = '{window_target(target)};
    target_pc = pc_at(lead + WINDOW_TARGET);
    window_place(ops, target_pc, targets);
    mem_latency = latency;
    if (lead != 0) begin
        arrive_at[pc_at(1)] = 1; // the branch and the micro-op beside it are one group
    end
    window_run(name, target_pc, 1, fences != 0);
endtask

// The wrong path of a load pair: PAIR_ISSUED micro-ops issue before the branch
// commits, ISSUE_RATE a cycle. PAIR_EDGE of them from the DIV on put the
// target's first load just behind the window, with COMMIT_LIMIT - 1 ADDIs ahead.
localparam int ISSUE_RATE = WIDTH < ISSUE_LIMIT ? WIDTH : ISSUE_LIMIT;
localparam int PAIR_ISSUED = ISSUE_RATE * INT_OP_LAT - 1;
localparam int PAIR_EDGE = COMMIT_LANES - (COMMIT_LIMIT - 1);
// From the branch's issue: the target's arrival, and the cycle by which the
// ADDIs and, with a two-cycle D-cache, the first load can commit.
localparam int PAIR_ARRIVES = INT_OP_LAT + 1 + FRONT_DELAY;
localparam int PAIR_READY = PAIR_ARRIVES + larger((COMMIT_LIMIT - 1) / ISSUE_RATE + MEM_OP_LAT + 2,
    COMMIT_LIMIT > 1 ? INT_OP_LAT + larger(MEM_OP_LAT - MEM_SRC_LAT, 0) : 0);
localparam regidx_t PAIR_BASE = regidx_t'(6); // the register the second target load reads

// The cycle from the branch's issue in which the DIV leaves.
function automatic int pair_cycle(input int removed);
    return (1 + PAIR_ISSUED - removed) / ISSUE_RATE + DIV_OP_LAT;
endfunction

task automatic pair_program(input int removed, input int loads, input int records, input logic waits,
        input int latency);
    uop_t ops [$];
    uop_t targets [$];
    word_t target_pc;
    int fillers; // wrong-path micro-ops between the DIV and the loads

    ops = {};
    fillers = removed - 1 - loads;
    for (int i = removed; i < PAIR_ISSUED; i++) begin
        ops.push_back(csr(CSR_SET, 5, ADDRESS_MSCRATCH, 0));
    end
    ops.push_back(divide(DIV_UNSIGNED, int'(PAIR_BASE), 0, 0));
    for (int i = 1; i <= fillers; i++) begin
        ops.push_back(records == 0 && i == fillers ? alu_ri(ALU_ADD, int'(PAIR_BASE), 0, 32'd64) :
            csr(CSR_SET, 5, ADDRESS_MSCRATCH, 0));
    end
    for (int i = 0; i < loads; i++) begin
        ops.push_back(window_load(2 + i));
    end
    target_pc = pc_at(ops.size() + 4);
    ops.push_front(cond_branch(CONDITION_EQ, 0, 0, target_pc - pc_at(0)));
    targets = {};
    for (int i = 0; i < records; i++) begin
        targets.push_back(alu_ri(ALU_ADD, int'(PAIR_BASE), 0, 32'd64));
    end
    targets.push_back(window_load(0));
    targets.push_back(load(ACCESS_WORD, 1'b0, 2, waits ? int'(PAIR_BASE) : 0, 32'd20));
    window_place(ops, target_pc, targets);
    mem_latency = latency;
    window_run($sformatf("load pair %0d.%0d.%0d.%0d.%0d", removed, loads, records, waits, latency), target_pc,
        records + 2, 1'b1);
endtask

task automatic run_load_pairs();
    for (int loads = 0; loads < 3; loads++) begin
        for (int removed = loads == 0 ? larger(PAIR_EDGE - 1, 1) : loads + 1; removed <= PAIR_EDGE + 1; removed++) begin
            for (int records = 0; records < COMMIT_LIMIT; records++) begin
                for (int waits = 0; waits < 2; waits++) begin
                    pair_program(removed, loads, records, waits != 0, 2);
                    pair_program(removed, loads, records, waits != 0, 6);
                end
            end
        end
    end
endtask

// The programs whose last load commits before gem5's loop commits it.
task automatic run_early_loads();
    uop_t ops [$];
    uop_t targets [$];
    int latency;
    int divides; // the DIV's issue, in cycles from the branch's
    int arrives; // the target's arrival, for which the first load enters as the DIV leaves

    latency = 2 + pair_cycle(2) - PAIR_READY; // the first target load answers by the cycle the DIV leaves
    if (M_EXTENSION && PAIR_ISSUED >= 2 && latency >= 2 && MEM_OP_LAT == 1 &&
            (COMMIT_LIMIT > 1 || MEM_OP_LAT <= MEM_SRC_LAT) && LSQ_CAPACITY >= 3 && COMMIT_LANES > COMMIT_LIMIT) begin
        pair_program(2, 1, COMMIT_LIMIT - 1, 1'b1, latency);
        expect_earlier("window, two answers", 1);
    end
    else begin
        $display("SKIP execute_tb window, two answers: needs a DIV that outlasts the target's first load, MEM_OP_LAT 1, a base that arrives in time, three memory-queue entries and more than COMMIT_LIMIT lanes");
    end

    divides = 2 - ISSUE_RATE;
    arrives = divides + DIV_OP_LAT - MEM_OP_LAT;
    if (M_EXTENSION && arrives >= PAIR_ARRIVES && divides + 2 + MEM_OP_LAT <= INT_OP_LAT && LSQ_CAPACITY >= 3 &&
            COMMIT_LANES >= 2) begin
        ops = '{cond_branch(CONDITION_EQ, 0, 0, word_t'(4 * WINDOW_TARGET)), divide(DIV_UNSIGNED, 5, 0, 0),
            window_load(2), window_load(3)};
        targets = '{window_load(0), window_load(1)};
        window_place(ops, pc_at(WINDOW_TARGET), targets);
        arrive_at[pc_at(WINDOW_TARGET)] = arrives;
        mem_latency = 6; // both wrong-path loads answer by the cycle the DIV leaves
        window_run("window, two discarded answers", pc_at(WINDOW_TARGET), 2, 1'b0);
        // In gem5's loop the second load enters as the first one commits or,
        // with COMMIT_LIMIT = 1, a cycle later, since that commit ends the loop.
        expect_earlier("window, two discarded answers", COMMIT_LIMIT > 1 ? mem_latency - 1 : mem_latency);
        for (int i = 2; i < 8; i++) begin
            targets.push_back(window_load(i));
        end
        window_place(ops, pc_at(WINDOW_TARGET), targets);
        arrive_at[pc_at(WINDOW_TARGET)] = arrives;
        mem_latency = 2;
        window_run("window, eight loads", pc_at(WINDOW_TARGET), 8, 1'b0);
        expect_earlier("window, eight loads", COMMIT_LIMIT > 1 ? 7 : 2);
    end
    else begin
        $display("SKIP execute_tb window, two discarded answers and eight loads: needs a branch that commits after two loads behind it have entered the memory unit, a DIV that outlasts the target's way there, three memory-queue entries and two lanes");
    end
endtask

task automatic run_window();
    uop_t ops [$];
    uop_t targets [$];

    window_programs = '{default: 0};
    window_delayed = '{default: 0};
    answers_delayed = '{default: 0};
    window_advanced = '{default: 0};
    window_most_late = 0;
    window_most_early = 0;
    gem5_leaving = 0;
    window_running = 1'b1;
    for (int long = 0; long < 2; long++) begin
        for (int lead = 0; lead < 2; lead++) begin
            for (int divides = 0; divides < (M_EXTENSION ? 2 : 1); divides++) begin
                foreach (WINDOW_FENCES[f]) begin
                    for (int tail = 0; tail < WINDOW_TAILS; tail++) begin
                        for (int target = 0; target < WINDOW_TARGETS; target++) begin
                            if (M_EXTENSION || (tail != 1 && target != 2)) begin
                                window_program($sformatf("window %0d.%0d.%0d.%0d.%0d.%0d", long, lead, divides,
                                    WINDOW_FENCES[f], tail, target), lead, divides != 0, WINDOW_FENCES[f], tail, target,
                                    long != 0 ? 12 + INT_OP_LAT : 4);
                            end
                        end
                    end
                end
            end
        end
    end
    if (window_delayed[0] + window_delayed[1] == window_programs[0] + window_programs[1]) begin
        $error("execute_tb: window: every program commits its target later than gem5's loop because of the window");
        errors++;
    end
    expect_coverage("window, targets behind the lanes", window_delayed[0] + window_delayed[1], COMMIT_LANES <= WINDOW_HELD,
        "a wrong path of COMMIT_LANES micro-ops that the in-flight queue holds beside a load and the branch");
    held_accesses = 0;
    if (M_EXTENSION) begin
        run_load_pairs();
    end
    expect_coverage("window, load pairs behind the lanes", held_accesses,
        M_EXTENSION && PAIR_ISSUED >= PAIR_EDGE && pair_cycle(PAIR_EDGE) >= PAIR_READY && LSQ_CAPACITY >= 2 &&
            (COMMIT_LIMIT > 1 || PAIR_EDGE > 1 || MEM_OP_LAT <= MEM_SRC_LAT),
        "a DIV, with COMMIT_LANES micro-ops issued behind it before the redirect, that outlasts the target's first load");
    expect_coverage("window, commits behind an answer", answers_delayed[0] + answers_delayed[1],
        M_EXTENSION && PAIR_ISSUED >= 2 && pair_cycle(2) >= PAIR_READY && LSQ_CAPACITY >= 3 && MEM_OP_LAT == 1,
        "a DIV that outlasts the target's first load, MEM_OP_LAT 1 and three memory-queue entries");
    for (int kind = 0; kind < 2; kind++) begin
        $display("execute_tb: window: %0d lanes, %0s a wrong-path FENCE or CSR read: of %0d programs %0d commit a target later than gem5's loop because of the window, %0d because of the one memory answer a cycle, and %0d commit one earlier",
            COMMIT_LANES, kind == 0 ? "without" : "with", window_programs[kind], window_delayed[kind],
            answers_delayed[kind], window_advanced[kind]);
    end
    $display("execute_tb: window: a target is at most %0d cycles late and %0d early; gem5's loop removes at most %0d micro-ops in a cycle",
        window_most_late, window_most_early, gem5_leaving);

    run_early_loads();
    if (SUPPLIED_TIMING && COMMIT_LIMIT == 2 && COMMIT_LANES >= 4) begin
        window_program("window, multiplier front", 0, 1'b1, 3, 1, 2, 4);
        expect_commit("window, multiplier front", pc_at(WINDOW_TARGET), pc_at(0), COMMIT_LANES > 4 ? 12 : 13);
        window_program("window, integer fronts", 1, 1'b1, 3, 2, 0, 4);
        expect_commit("window, integer fronts", pc_at(1 + WINDOW_TARGET), pc_at(1), COMMIT_LANES > 4 ? 12 : 13);
        ops = '{divide(DIV_UNSIGNED, 9, 0, 0), window_load(0),
            cond_branch(CONDITION_EQ, 0, 0, word_t'(4 * WINDOW_TARGET)), window_load(1),
            alu_ri(ALU_ADD, 5, 0, 32'd128), alu_ri(ALU_ADD, 12, 0, 32'd1), divide(DIV_UNSIGNED, 10, 0, 0),
            multiply(MUL_LOW, 11, 0, 0), load(ACCESS_WORD, 1'b0, 6, 5, 32'd0)};
        targets = '{csr(CSR_SET, 7, ADDRESS_MSCRATCH, 0)};
        window_place(ops, pc_at(2 + WINDOW_TARGET), targets);
        mem_latency = 15;
        arrive_at[pc_at(2)] = 7;
        arrive_at[pc_at(4)] = 8;
        window_run("window, every front and an answer", pc_at(2 + WINDOW_TARGET), 1, 1'b0);
        expect_commit("window, every front and an answer", pc_at(2 + WINDOW_TARGET), pc_at(0),
            COMMIT_LANES > 6 ? 23 : 24);
    end
    window_running = 1'b0;
endtask
