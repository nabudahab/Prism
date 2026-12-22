// commit_bus case of execute_tb: a consumer that has issued and waits for a
// load whose value appears only at the load's commit.
//
// ADD program, with a one-cycle D-cache: addi x3 and addi x5, then, once both
// have retired, div x1 and sw x3 [0], lw x4 of the stored word [1], add x6, x4,
// x5 [2], sub x7, x4, x5 [3], with the group's arrival offset in brackets. The
// load waits in the memory unit for the store, which commits behind the DIV.
// DIVU program: as above with divu and remu as the consumers and a load of
// another word behind the first DIV. The D-cache outlasts DIV_ISSUE_LAT, the
// second division and the load latency the scoreboard assumes, so that load
// holds the store's commit until the divider has taken the DIVU. The three
// accesses must enter the memory unit while the first DIV is at the head,
// because commit does not run while a load waits there.
// In both, the load of the stored word commits with the store's data as it is
// placed, so memory_result never carries it. The first consumer issues on the
// scoreboard's assumed latency and captures the value at the end of that
// commit. LOAD_USE_BYPASS covers memory_result alone, so the unit starts in the
// next cycle with either setting, and the consumer commits as soon as its
// result is registered: at the load's commit + 2 for the ADD and + 1 +
// DIV_CYCLES for the DIVU. gem5 computes at commit, so both would commit with
// the load or a cycle later.
// Run: make sim source/core_tiles/minor/core.toml BENCH=execute_tb
localparam int DIV_ARRIVES = larger(8, INT_OP_LAT + 2); // both ADDIs have retired

task automatic commit_bus_program(input string name, input logic divides);
    uop_t ops [$];
    word_t load_pc; // the load of the stored word; its first consumer follows
    word_t consumer_pc;
    int op_latency; // of the consumer's unit
    int expected;

    ops = '{alu_ri(ALU_ADD, 3, 0, 32'h1234_5678), alu_ri(ALU_ADD, 5, 0, 32'd1000), divide(DIV_SIGNED, 1, 0, 0)};
    if (divides) begin
        ops.push_back(load(ACCESS_WORD, 1'b0, 2, 0, 32'd16));
    end
    ops.push_back(store(ACCESS_WORD, 3, 0, 32'd128));
    load_pc = pc_at(ops.size());
    consumer_pc = load_pc + 32'd4;
    ops.push_back(load(ACCESS_WORD, 1'b0, 4, 0, 32'd128));
    ops.push_back(divides ? divide(DIV_UNSIGNED, 6, 4, 5) : alu_rr(ALU_ADD, 6, 4, 5));
    ops.push_back(divides ? divide(REM_UNSIGNED, 7, 4, 5) : alu_rr(ALU_SUB, 7, 4, 5));

    clear_program();
    foreach (ops[i]) begin
        place(pc_at(i), ops[i]);
    end
    mem_latency = divides ? DIV_ISSUE_LAT + DIV_OP_LAT + MEM_EXTRA_ASSUMED_LAT : 1;
    arrive_at[pc_at(2)] = DIV_ARRIVES;
    if (!divides) begin
        arrive_at[load_pc] = DIV_ARRIVES + 1;
        arrive_at[consumer_pc] = DIV_ARRIVES + 2;
        arrive_at[consumer_pc + 32'd4] = DIV_ARRIVES + 3;
    end
    start_program();
    run_until(pc_at(ops.size()), name);

    expect_load_results(name, 0, 1, 0);
    // The consumer's token is at its unit's front before its result can be
    // registered, so the commit waits for the data alone.
    op_latency = divides ? DIV_OP_LAT : INT_OP_LAT;
    expected = commit_cycle[load_pc] + 1 + (divides ? DIV_CYCLES : 1);
    if (issue_cycle[consumer_pc] >= commit_cycle[load_pc] || issue_cycle[consumer_pc] + op_latency >= expected) begin
        $error("execute_tb: %s: the consumer issues at cycle %0d, too late to wait for the load's commit at %0d", name,
            issue_cycle[consumer_pc], commit_cycle[load_pc]);
        errors++;
    end
    if (commit_cycle[consumer_pc] != expected) begin
        $error("execute_tb: %s: the consumer commits at cycle %0d, expected %0d (load committed %0d)", name,
            commit_cycle[consumer_pc], expected, commit_cycle[load_pc]);
        errors++;
    end
endtask

// In cycles from the DIV's issue, the load commits at DIV_OP_LAT + 1 or, with
// COMMIT_LIMIT = 1, a cycle later, and the ADD two cycles after it. The ADD
// must issue before the first and reach its unit's front before the second.
// The load issues a cycle after the store, which shares the DIV's cycle if two
// micro-ops arrive and issue in one. The ADD issues in a later cycle than the
// load, once the scoreboard lets it.
localparam int LOAD_ISSUES = WIDTH == 2 && ISSUE_LIMIT == 2 ? 1 : 2;
localparam int ADD_ISSUES = LOAD_ISSUES + larger(1, MEM_OP_LAT + MEM_EXTRA_ASSUMED_LAT - INT_SRC_LAT);
localparam bit ADD_WAITS = ADD_ISSUES <= DIV_OP_LAT && ADD_ISSUES + INT_OP_LAT < DIV_OP_LAT + 3;
localparam bit DIVU_WAITS = LSQ_CAPACITY >= 3 && DIV_OP_LAT >= MEM_OP_LAT + 3;

task automatic run_commit_bus();
    if (!M_EXTENSION || MEM_EXTRA_ASSUMED_LAT == 0 || !(ADD_WAITS || DIVU_WAITS)) begin
        skip_reason = "needs MEM_EXTRA_ASSUMED_LAT above 0 for a consumer to issue ahead of the load's commit, and a DIV that holds that commit until the consumer waits";
        return;
    end
    if (ADD_WAITS) begin
        commit_bus_program("commit bus, ADD", 1'b0);
    end
    else begin
        $display("SKIP execute_tb commit bus, ADD: needs a DIV that outlasts the ADD's way to its unit's front");
    end
    if (DIVU_WAITS) begin
        commit_bus_program("commit bus, DIVU", 1'b1);
    end
    else begin
        $display("SKIP execute_tb commit bus, DIVU: needs three memory-queue entries and a DIV that outlasts three accesses' issue");
    end
endtask
