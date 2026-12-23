// timelines case of execute_tb: the commit cycles of worked programs with the
// supplied core.toml timing and a two-cycle D-cache, unless stated. t is the
// cycle the first listed micro-op is on group_in; later micro-ops follow one
// group per cycle. The cycles below are execute's with COMMIT_LIMIT = 2 and
// LOAD_USE_BYPASS = 1, and gem5's too except in the last group, which gives
// both. With COMMIT_LIMIT = 1 the commit loop ends behind its first record: the
// second record of a cycle moves to the next one, an access that waits for the
// first enters the memory unit a cycle later, and the expected cycles move with
// them. The cycles apply to the supplied unit timing alone.
//   independent: A, B commit at t+3.
//   chain: A -> B -> C commit at t+3, t+4, t+5.
//   alu-mul-alu: A at t+3, the MUL using A at t+6, the add using the MUL at
//     t+7.
//   load-use: the load commits at t+3, its consumer at t+4 (the memory issue
//     limit keeps the consumer out of the load's issue cycle).
//   access ends issue: a store, then three independent adds. The memory issue
//     limit ends issue behind the store, so the adds issue from t+1: the store
//     commits at t+1, the first two adds at t+4 and the third at t+5.
//   address: an addi then a load through it: t+3 and t+5.
//   store-load: a store then a load of its word: the store commits through
//     memory_immediate at t+1, the forwarded load at t+2.
//   store-load-use: an addi, a store of its result, a load of that word and a
//     consumer of the load. The store commits with the addi at t+3, the
//     forwarded load at t+4. The consumer issues in that cycle and takes the
//     value from the commit (the forwarded load drives no memory_result): it
//     commits at t+7.
//   divide: a DIV (div by zero) and nine independent adds: DIV and A1 at
//     t+9, A2 and A3 at t+10, A4 and A5 at t+11 (both integer units stall
//     behind the DIV).
//   mispredict: a taken branch predicted not taken commits at t+3; the
//     target, refetched by the front-end model, commits at t+11.
//   loads: three independent loads at the head commit at t+3, t+5, t+7. The
//     commit loop does not run while the head waits for its data, so each one
//     enters the memory unit behind the commit of the one before it.
//   late load: with a three-cycle D-cache a load's consumer receives its
//     operand one cycle after the scoreboard assumed. With LOAD_USE_BYPASS
//     the consumer starts in the cycle of the load data and both commit at
//     t+4, as in gem5; without it the consumer commits at t+5.
// Timelines that place micro-ops in later groups (arrival offsets from t in
// brackets):
//   push before pop: addi and sw [0], lw of another word [2]. The load
//     enters the memory unit at t+3 before the store pops in the same cycle,
//     so it waits for the store and is sent at t+4: addi and sw at t+3, the
//     load at t+6.
//   pop before push: two addis [0], sw [1], lw of another word [3]. The
//     addis commit at t+3 and use the commit limit; at t+4 the store pops
//     first and the load, sent in the same cycle, commits at t+6.
//   load bypass: lw [0], lw [1], an addi using the second load [2]. The
//     second load's data arrives at t+4, a cycle after the scoreboard
//     assumed: loads at t+3 and t+5, the addi with the second load at t+5
//     (t+6 without LOAD_USE_BYPASS).
//   result at commit: div and lw x1 [0], lw x2 [7], addis using x2 and x1
//     [8], the last two groups a cycle later with COMMIT_LIMIT = 1. The first
//     load's data arrives long before it commits with the div
//     at t+9, in the cycle memory_result carries the second load, whose
//     consumer is waiting for it.
//   address at commit: the same with a one-byte second load and a load from
//     the address it returns in place of the addis [8]. The third load takes
//     its address from memory_result at t+9, waits for the second load to
//     commit at t+10, enters the memory unit in that cycle and commits at t+12.
//   result after commit: with a one-cycle D-cache, div and sw [0], lw of the
//     stored word and lw of another word [1], addis using each [2]. Both
//     loads wait in the memory unit for the store, which commits with the div
//     at t+9. The first one takes its value from the store and commits as it
//     is placed, so memory_result never carries it; the second one's data
//     follows in the next cycle, with both consumers waiting.
//   csr operand: addi x5 and csrrw mscratch, x5 [0] both commit at t+3: the
//     CSR takes x5 from the addi committing in the same cycle; a csrrs reads
//     the value back. csr load operand: the same with a load in place of the
//     addi, both at t+3.
// Timelines where Minor commits later than gem5 because a multi-cycle unit
// starts only when the load data arrives (gem5 executes at commit):
//   load to mul: div and sw [0], lw of another word [1] (held behind the
//     store until the store commits with the div at t+9), mul using the
//     load [4]: the load at t+12, the mul at t+13 (gem5 t+12; t+14 without
//     LOAD_USE_BYPASS).
//   load to div: a load with a 20-cycle D-cache and a div using it [3]: the
//     load at t+21, the div at t+28 (gem5 t+21; t+29 without
//     LOAD_USE_BYPASS).
//   store behind a late mul: a load with an 8-cycle D-cache, a mul using it, a
//     second load and a store. gem5 commits the mul with the first load, so the
//     second load is its head and no access enters the memory unit until that
//     load commits. The mul commits a cycle later here, and the store still
//     enters no earlier than the second load's commit.
// Run: make sim source/core_tiles/minor/core.toml BENCH=execute_tb

// The expected value for this build's COMMIT_LIMIT.
function automatic int by_limit(input int scalar, input int dual);
    return COMMIT_LIMIT == 1 ? scalar : dual;
endfunction

task automatic timeline_program(input string name, input uop_t ops [$], input int latency);
    clear_program();
    mem_latency = latency;
    foreach (ops[i]) begin
        place(pc_at(i), ops[i]);
    end
    start_program();
    run_until(pc_at(ops.size()), name);
endtask

// As timeline_program; arrivals holds pairs of a micro-op index and the
// arrival offset of the group that index starts.
task automatic staged_program(input string name, input uop_t ops [$], input int arrivals [$], input int latency);
    clear_program();
    mem_latency = latency;
    foreach (ops[i]) begin
        place(pc_at(i), ops[i]);
    end
    for (int pair = 0; pair + 1 < arrivals.size(); pair += 2) begin
        arrive_at[pc_at(arrivals[pair])] = arrivals[pair + 1];
    end
    start_program();
    run_until(pc_at(ops.size()), name);
endtask

task automatic run_timelines();
    uop_t ops [$];

    if (!SUPPLIED_TIMING) begin
        skip_reason = "the unit timing is not the supplied core.toml's";
        return;
    end

    ops = '{alu_ri(ALU_ADD, 1, 0, 32'd1), alu_ri(ALU_ADD, 2, 0, 32'd2)};
    timeline_program("independent", ops, 2);
    expect_commit("independent A", pc_at(0), pc_at(0), 3);
    expect_commit("independent B", pc_at(1), pc_at(0), by_limit(4, 3));

    ops = '{alu_ri(ALU_ADD, 1, 0, 32'd1), alu_ri(ALU_ADD, 2, 1, 32'd1), alu_ri(ALU_ADD, 3, 2, 32'd1)};
    timeline_program("chain", ops, 2);
    expect_commit("chain A", pc_at(0), pc_at(0), 3);
    expect_commit("chain B", pc_at(1), pc_at(0), 4);
    expect_commit("chain C", pc_at(2), pc_at(0), 5);

    ops = '{alu_ri(ALU_ADD, 1, 0, 32'd3), multiply(MUL_LOW, 2, 1, 1), alu_rr(ALU_ADD, 3, 2, 1)};
    timeline_program("alu-mul-alu", ops, 2);
    expect_commit("alu-mul-alu A", pc_at(0), pc_at(0), 3);
    expect_commit("alu-mul-alu M", pc_at(1), pc_at(0), 6);
    expect_commit("alu-mul-alu D", pc_at(2), pc_at(0), 7);

    ops = '{load(ACCESS_WORD, 1'b0, 1, 0, 32'd16), alu_ri(ALU_ADD, 2, 1, 32'd1)};
    timeline_program("load-use", ops, 2);
    expect_commit("load-use L", pc_at(0), pc_at(0), 3);
    expect_commit("load-use A", pc_at(1), pc_at(0), 4);

    ops = '{store(ACCESS_WORD, 0, 0, 32'd128), alu_ri(ALU_ADD, 1, 0, 32'd1), alu_ri(ALU_ADD, 2, 0, 32'd2),
        alu_ri(ALU_ADD, 3, 0, 32'd3)};
    timeline_program("access ends issue", ops, 2);
    expect_commit("access ends issue S", pc_at(0), pc_at(0), 1);
    expect_commit("access ends issue A", pc_at(1), pc_at(0), 4);
    expect_commit("access ends issue B", pc_at(2), pc_at(0), by_limit(5, 4));
    expect_commit("access ends issue C", pc_at(3), pc_at(0), by_limit(6, 5));

    ops = '{alu_ri(ALU_ADD, 2, 0, 32'd64), load(ACCESS_WORD, 1'b0, 3, 2, 32'd4)};
    timeline_program("address", ops, 2);
    expect_commit("address A", pc_at(0), pc_at(0), 3);
    expect_commit("address L", pc_at(1), pc_at(0), by_limit(6, 5));

    ops = '{store(ACCESS_WORD, 0, 0, 32'd128), load(ACCESS_WORD, 1'b0, 4, 0, 32'd128)};
    timeline_program("store-load", ops, 2);
    expect_commit("store-load S", pc_at(0), pc_at(0), 1);
    expect_commit("store-load L", pc_at(1), pc_at(0), 2);

    ops = '{alu_ri(ALU_ADD, 1, 0, 32'h123), store(ACCESS_WORD, 1, 0, 32'd128), load(ACCESS_HALF, 1'b0, 4, 0, 32'd130),
        alu_ri(ALU_ADD, 5, 4, 32'd1)};
    timeline_program("store-load-use", ops, 2);
    expect_commit("store-load-use S", pc_at(1), pc_at(1), by_limit(4, 3));
    expect_commit("store-load-use L", pc_at(2), pc_at(1), by_limit(5, 4));
    expect_commit("store-load-use A", pc_at(3), pc_at(1), by_limit(8, 7));

    ops = '{divide(DIV_SIGNED, 5, 6, 7)};
    for (int i = 1; i <= 9; i++) begin
        ops.push_back(alu_ri(ALU_ADD, 8 + i % 4, 0, word_t'(i)));
    end
    timeline_program("divide", ops, 2);
    expect_commit("divide D", pc_at(0), pc_at(0), 9);
    expect_commit("divide A1", pc_at(1), pc_at(0), by_limit(10, 9));
    expect_commit("divide A2", pc_at(2), pc_at(0), by_limit(11, 10));
    expect_commit("divide A3", pc_at(3), pc_at(0), by_limit(12, 10));
    expect_commit("divide A4", pc_at(4), pc_at(0), by_limit(13, 11));
    expect_commit("divide A5", pc_at(5), pc_at(0), by_limit(14, 11));

    // B at pc_at(0) jumps to X at pc_at(8); pc_at(1..7) is the wrong path.
    ops = '{cond_branch(CONDITION_EQ, 0, 0, 32'd32)};
    for (int i = 1; i < 8; i++) begin
        ops.push_back(alu_ri(ALU_ADD, 4 + i, 0, word_t'(i)));
    end
    ops.push_back(alu_ri(ALU_ADD, 3, 0, 32'd5));
    timeline_program("mispredict", ops, 2);
    expect_commit("mispredict B", pc_at(0), pc_at(0), 3);
    expect_commit("mispredict X", pc_at(8), pc_at(0), 11);

    ops = '{load(ACCESS_WORD, 1'b0, 1, 0, 32'd0), load(ACCESS_WORD, 1'b0, 2, 0, 32'd4),
        load(ACCESS_WORD, 1'b0, 3, 0, 32'd8)};
    timeline_program("loads", ops, 2);
    expect_commit("loads L1", pc_at(0), pc_at(0), 3);
    expect_commit("loads L2", pc_at(1), pc_at(0), by_limit(6, 5));
    expect_commit("loads L3", pc_at(2), pc_at(0), by_limit(9, 7));

    ops = '{load(ACCESS_WORD, 1'b0, 1, 0, 32'd16), alu_ri(ALU_ADD, 2, 1, 32'd1)};
    timeline_program("late load", ops, 3);
    expect_commit("late load L", pc_at(0), pc_at(0), 4);
    expect_commit("late load A", pc_at(1), pc_at(0), LOAD_USE_BYPASS != 0 ? by_limit(5, 4) : 5);

    // x10 and x11 are zero: sw x11, 0(x10); lw x6, 4(x10).
    ops = '{alu_ri(ALU_ADD, 5, 0, 32'd1), store(ACCESS_WORD, 11, 10, 32'd0), load(ACCESS_WORD, 1'b0, 6, 10, 32'd4)};
    staged_program("push before pop", ops, '{2, 2}, 2);
    expect_commit("push before pop A", pc_at(0), pc_at(0), 3);
    expect_commit("push before pop S", pc_at(1), pc_at(0), by_limit(4, 3));
    expect_commit("push before pop L", pc_at(2), pc_at(0), by_limit(7, 6));

    ops = '{alu_ri(ALU_ADD, 1, 0, 32'd1), alu_ri(ALU_ADD, 2, 0, 32'd2), store(ACCESS_WORD, 0, 0, 32'd128),
        load(ACCESS_WORD, 1'b0, 3, 0, 32'd68)};
    staged_program("pop before push", ops, '{2, 1, 3, 3}, 2);
    expect_commit("pop before push A1", pc_at(0), pc_at(0), 3);
    expect_commit("pop before push A2", pc_at(1), pc_at(0), by_limit(4, 3));
    expect_commit("pop before push S", pc_at(2), pc_at(0), by_limit(5, 4));
    expect_commit("pop before push L", pc_at(3), pc_at(0), by_limit(8, 6));

    ops = '{load(ACCESS_WORD, 1'b0, 1, 0, 32'd0), load(ACCESS_WORD, 1'b0, 2, 0, 32'd4), alu_ri(ALU_ADD, 3, 2, 32'd1)};
    staged_program("load bypass", ops, '{1, 1, 2, 2}, 2);
    expect_commit("load bypass L1", pc_at(0), pc_at(0), 3);
    expect_commit("load bypass L2", pc_at(1), pc_at(0), by_limit(6, 5));
    expect_commit("load bypass A", pc_at(2), pc_at(0), LOAD_USE_BYPASS != 0 ? by_limit(7, 5) : by_limit(7, 6));

    ops = '{divide(DIV_SIGNED, 5, 11, 12), load(ACCESS_WORD, 1'b0, 1, 0, 32'd0), load(ACCESS_WORD, 1'b0, 2, 0, 32'd4),
        alu_ri(ALU_ADD, 3, 2, 32'd1), alu_ri(ALU_ADD, 4, 1, 32'd1)};
    staged_program("result at commit", ops, '{2, by_limit(8, 7), 3, by_limit(9, 8)}, 2);
    expect_commit("result at commit D", pc_at(0), pc_at(0), 9);
    expect_commit("result at commit L1", pc_at(1), pc_at(0), by_limit(10, 9));
    expect_commit("result at commit L2", pc_at(2), pc_at(0), by_limit(11, 10));
    expect_commit("result at commit A2", pc_at(3), pc_at(0), by_limit(12, 11));
    expect_commit("result at commit A1", pc_at(4), pc_at(0), by_limit(13, 11));
    expect_load_results("result at commit", 1, 0, 0);

    ops = '{divide(DIV_SIGNED, 5, 11, 12), load(ACCESS_WORD, 1'b0, 1, 0, 32'd0), load(ACCESS_BYTE, 1'b1, 2, 0, 32'd4),
        load(ACCESS_BYTE, 1'b1, 3, 2, 32'd0)};
    staged_program("address at commit", ops, '{2, by_limit(8, 7), 3, by_limit(9, 8)}, 2);
    expect_commit("address at commit L1", pc_at(1), pc_at(0), by_limit(10, 9));
    expect_commit("address at commit L2", pc_at(2), pc_at(0), by_limit(11, 10));
    expect_commit("address at commit L3", pc_at(3), pc_at(0), by_limit(14, 12));
    expect_load_results("address at commit", 1, 0, 0);

    ops = '{divide(DIV_SIGNED, 1, 0, 0), store(ACCESS_WORD, 3, 0, 32'd128), load(ACCESS_WORD, 1'b0, 4, 0, 32'd128),
        load(ACCESS_WORD, 1'b0, 5, 0, 32'd64), alu_ri(ALU_ADD, 6, 4, 32'd1), alu_ri(ALU_ADD, 7, 5, 32'd1)};
    staged_program("result after commit", ops, '{2, 1, 4, 2}, 1);
    expect_commit("result after commit S", pc_at(1), pc_at(0), by_limit(10, 9));
    expect_commit("result after commit L1", pc_at(2), pc_at(0), by_limit(11, 10));
    expect_commit("result after commit L2", pc_at(3), pc_at(0), by_limit(13, 12));
    expect_commit("result after commit A1", pc_at(4), pc_at(0), by_limit(14, 12));
    expect_commit("result after commit A2", pc_at(5), pc_at(0), by_limit(15, 13));
    expect_load_results("result after commit", 0, 1, 1);

    ops = '{alu_ri(ALU_ADD, 5, 0, 32'd8), csr(CSR_WRITE, 0, ADDRESS_MSCRATCH, 5), csr(CSR_SET, 6, ADDRESS_MSCRATCH, 0)};
    timeline_program("csr operand", ops, 2);
    expect_commit("csr operand A", pc_at(0), pc_at(0), 3);
    expect_commit("csr operand C", pc_at(1), pc_at(0), by_limit(4, 3));

    ops = '{load(ACCESS_WORD, 1'b0, 5, 0, 32'd16), csr(CSR_WRITE, 0, ADDRESS_MSCRATCH, 5),
        csr(CSR_SET, 6, ADDRESS_MSCRATCH, 0)};
    timeline_program("csr load operand", ops, 2);
    expect_commit("csr load operand L", pc_at(0), pc_at(0), 3);
    expect_commit("csr load operand C", pc_at(1), pc_at(0), by_limit(4, 3));

    // div x5, x11, x12; sw x13, 0(x10); lw x6, 4(x10); mul x7, x6, x6.
    ops = '{divide(DIV_SIGNED, 5, 11, 12), store(ACCESS_WORD, 13, 10, 32'd0), load(ACCESS_WORD, 1'b0, 6, 10, 32'd4),
        multiply(MUL_LOW, 7, 6, 6)};
    staged_program("load to mul", ops, '{2, 1, 3, 4}, 2);
    expect_commit("load to mul D", pc_at(0), pc_at(0), 9);
    expect_commit("load to mul S", pc_at(1), pc_at(0), by_limit(10, 9));
    expect_commit("load to mul L", pc_at(2), pc_at(0), by_limit(13, 12));
    expect_commit("load to mul M", pc_at(3), pc_at(0), by_limit(14, 13) + (LOAD_USE_BYPASS != 0 ? 0 : 1));

    ops = '{load(ACCESS_WORD, 1'b0, 6, 0, 32'd8), divide(DIV_UNSIGNED, 7, 6, 6)};
    staged_program("load to div", ops, '{1, 3}, 20);
    expect_commit("load to div L", pc_at(0), pc_at(0), 21);
    expect_commit("load to div D", pc_at(1), pc_at(0), LOAD_USE_BYPASS != 0 ? 28 : 29);

    ops = '{load(ACCESS_WORD, 1'b0, 6, 0, 32'd8), multiply(MUL_LOW, 7, 6, 6), load(ACCESS_WORD, 1'b0, 8, 0, 32'd12),
        store(ACCESS_WORD, 0, 0, 32'd68)};
    timeline_program("store behind a late mul", ops, 8);
    expect_commit("store behind a late mul M", pc_at(1), pc_at(0), LOAD_USE_BYPASS != 0 ? 10 : 11);
    expect_request_after("store behind a late mul", 32'd68, pc_at(2));
endtask
