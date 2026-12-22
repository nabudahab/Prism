// frontend_tb case training: counter updates that one squash releases. The
// taken outcome of a loop branch commits the branches in front of it too, and
// gem5 trains all of them before the lookup of the redirected loop, two
// cycles later (three with one lane): the loop branch, primed to counter 1,
// is at 2 by then and predicted taken from its second execution on.
// A jump ALIAS bytes above a branch shares its counter and trains it from 0
// to 1. Twelve slots in front of the loop hold never-taken branches or nops.
// Slots, loop and the jumps around them take distinct counters in a table of
// 32, the smallest one, so every branch keeps its own counter.
// - Four changes: three primed branches train from 1 to 0, then the loop
//   branch.
// - One change behind twelve branches whose counters stay at 0.
// The outcome counts are derived from gem5's rule by hand. Redirect and
// predicted-taken latencies are checked as in the other exact cases.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb
localparam word_t SLOTS_BASE = 32'h100;
localparam int SLOTS = 12;
localparam word_t LOOP_HEAD = SLOTS_BASE + 2 * SLOTS;
localparam word_t LOOP_BRANCH = LOOP_HEAD + 2;

// The last primed slots hold branches at counter 1, the saturated ones before
// them branches at counter 0.
task automatic load_training(input int primed, input int saturated);
    word_t jump;

    org(32'h0);
    put16(rvc_li(8, 4)); // 0x000 c.li x8, 4
    put16(rvc_li(9, 0)); // 0x002 c.li x9, 0, then c.nop up to 0x01c
    org(32'h01c);
    jump = (primed > 0 ? SLOTS_BASE + 2 * (SLOTS - 1) : LOOP_BRANCH) + ALIAS;
    put32(rv_jal(0, jump - here)); // 0x01c jal x0, the first priming jump
    for (int index = 1; index <= primed; index++) begin
        org(jump);
        jump = (index < primed ? SLOTS_BASE + 2 * (SLOTS - 1 - index) : LOOP_BRANCH) + ALIAS;
        put16(rvc_jump(1'b0, jump - here)); // c.j to the next priming jump
    end
    org(LOOP_BRANCH + ALIAS);
    put16(rvc_jump(1'b0, 34)); // the loop branch's priming jump: c.j to the jal below
    org(LOOP_BRANCH + ALIAS + 34);
    put32(rv_jal(0, SLOTS_BASE - here)); // jal x0, SLOTS_BASE
    org(SLOTS_BASE);
    for (int index = 0; index < SLOTS; index++) begin
        if (index >= SLOTS - primed - saturated) begin
            put16(rvc_branch(1'b1, 9, 32'h40)); // c.bnez x9, .+0x40
        end
        else begin
            put16(rvc_addi(0, 0)); // c.nop
        end
    end
    put16(rvc_addi(8, -1)); // LOOP_HEAD: c.addi x8, -1
    put16(rvc_branch(1'b1, 8, -2)); // LOOP_BRANCH: c.bnez x8, LOOP_HEAD
    done_pc = here;
    put32(rv_addi(0, 0, 0)); // done: nop
endtask

task automatic case_training();
    reset_case("training four changes", 1'b1);
    load_training(3, 0);
    run_case();
    expect_outcomes(LOOP_BRANCH, 1, 2, 1, 0);

    reset_case("training one change behind saturated updates", 1'b1);
    load_training(0, SLOTS);
    run_case();
    expect_outcomes(LOOP_BRANCH, 1, 2, 1, 0);
endtask
