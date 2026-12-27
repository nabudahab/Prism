// system case of execute_tb: directed programs through the bench's trap
// handler (mtval, mcause, mepc + 4 for exceptions, MRET), each checked record
// by record against the reference model.
//   MRET pair: MRET takes an integer pipeline while the next ADDI issues
//     to the other one. Only the return retires.
//   exceptions: ECALL, EBREAK, an illegal CSR address, an illegal-instruction
//     micro-op, a fetch fault (any_unit), a misaligned load and an
//     out-of-range store, each between ALU micro-ops that must commit.
//   csr: CSR writes, sets and clears of mscratch read back, and a CSR whose
//     value feeds a dependent add.
//   csr legality: reads of the read-only cycle and mhartid, a CSRRS that
//     writes nothing to cycle and a write of mcycle retire; writes of cycle and
//     mhartid and a read of an unimplemented address trap.
//   branches: correct, wrong-target and not-taken predictions, JAL, JALR
//     call and return.
//   forced branches: an ECALL predicted taken to the trap vector and an MRET
//     predicted taken to its return address each report BRANCH_UNPREDICTED
//     and advance the stream (gem5 forces a branch after serialize-after).
//   interrupt: a level raised during a loop is taken once and the loop
//     completes after MRET; the bench lowers the level at trap entry.
//   interrupt with a full buffer: adds fill the input buffer behind one of
//     three holders. One run for each cycle in which the level can rise while
//     the buffer fills and empties.
//     holder 0: a load whose D-cache takes longer than the buffer to fill, and
//       whose commit frees the adds' units. The units take the first INT_UNITS
//       * INT_OP_LAT adds.
//     1: the same load and LSQ_CAPACITY + MEM_OP_LAT loads behind it. The
//       memory unit and the pipeline in front of it hold that many together,
//       so the last load and the adds stay in the buffer until the first load
//       has answered, whatever the integer units.
//     2, with M: a second DIV, which issues when DIV_ISSUE_LAT has passed.
//   interrupt at a redirect: the same for a loop whose taken branch is
//     predicted not taken. Some interrupts are taken in the cycle after a
//     redirect commits, in which a group of the old stream still arrives.
//   wfi: WFI suspends fetch; a wake without an enabled interrupt resumes
//     after the WFI, and an enabled interrupt during the sleep enters the
//     handler with mepc after the WFI.
//   fence: a store, FENCE (done FENCE_DELAY cycles after its request), a
//     load of the stored word, and FENCE.I (serialize-after).
//   full in-flight queue: INFLIGHT_DEPTH + 8 FENCEs, which occupy no functional
//     unit, behind a load whose D-cache outlasts their issue. They issue until
//     INFLIGHT_DEPTH micro-ops are in flight, then one by one as the oldest
//     ones commit.
//   store and csr: a store behind a FENCE, with a csrrw of mscratch next to it.
//     Both are in flight when the FENCE commits, so in the next cycle the
//     store enters the memory unit, is answered by memory_immediate and commits,
//     and the csrrw makes its request in that same cycle (with COMMIT_LIMIT = 1
//     in the next one). A store that commits lets the csrrw write; one that
//     faults traps, and the csrrw must not request: its second execution,
//     behind the handler, reads the old value. Zero to three ADDIs put the
//     store at either tag parity for both outcomes; with one input-buffer slot
//     they also change how much of the wrong path issues, and one parity for
//     each outcome will do. They precede the first csrrw, because ADDIs behind
//     it also issue on its wrong path and move the store by an even number of
//     tags.
//   halt: a terminal WFI commits with halt and nothing commits after it.
// Run: make sim source/core_tiles/minor/core.toml BENCH=execute_tb
task automatic system_program(input string name, input uop_t ops [$]);
    clear_program();
    place_handler();
    foreach (ops[i]) begin
        place(pc_at(i), ops[i]);
    end
endtask

// Counting loop: x1 counts to x2 = iterations, then falls through. Two
// micro-ops before the loop, two in it.
function automatic void counting_loop(ref uop_t ops [$], input int iterations);
    ops.push_back(alu_ri(ALU_ADD, 1, 0, 32'd0));
    ops.push_back(alu_ri(ALU_ADD, 2, 0, word_t'(iterations)));
    ops.push_back(alu_ri(ALU_ADD, 1, 1, 32'd1));
    ops.push_back(cond_branch(CONDITION_LT, 1, 2, -32'sd4));
endfunction

// Immediate store answers with a csrrw in the next lane, by outcome and the
// parity of the store's tag.
logic [1:0] pair_outcomes [2]; // [fault]: parities seen

always @(posedge clk) begin
    if (n_rst && running_case == "system" && memory_request.valid && memory_immediate.valid && memory_request.store &&
            (memory_commit || trap.valid)) begin
        if (dut.count > 1 && program_memory.exists(commits[0].pc + 32'd4) != 0 &&
                program_memory[commits[0].pc + 32'd4].kind == KIND_CSR &&
                issue_cycle.exists(commits[0].pc + 32'd4) != 0 && issue_cycle[commits[0].pc + 32'd4] < cycle) begin
            pair_outcomes[memory_immediate.fault][memory_immediate.tag[0]] <= 1'b1;
            // With COMMIT_LIMIT = 1 the store ends the commit loop.
            if (system_request.valid !== (COMMIT_LIMIT > 1 && !memory_immediate.fault)) begin
                $error("execute_tb: cycle %0d: system_request.valid is %0d beside a store with fault %0d", cycle,
                    system_request.valid, memory_immediate.fault);
                errors++;
            end
        end
    end
end

task automatic run_system();
    uop_t ops [$];
    uop_t op;
    int latency; // of the D-cache
    int wrong_path; // micro-ops behind the branch of "interrupt at a redirect"

    // With mepc at its reset value, the return redirects to address zero.
    clear_program();
    place(pc_at(0), mret());
    place(pc_at(1), alu_ri(ALU_ADD, 1, 0, 32'd1));
    start_program();
    run_until('0, "MRET pair");
    if (WIDTH == 2 && ISSUE_LIMIT == 2 && INT_UNITS >= 2 &&
            (issue_cycle.exists(pc_at(1)) == 0 || issue_cycle[pc_at(0)] != issue_cycle[pc_at(1)])) begin
        $error("execute_tb: MRET and the following ADDI must issue together");
        errors++;
    end

    ops = '{alu_ri(ALU_ADD, 1, 0, 32'd5), no_cost(KIND_ECALL), alu_ri(ALU_ADD, 2, 1, 32'd1),
        no_cost(KIND_EBREAK), alu_ri(ALU_ADD, 3, 2, 32'd1), csr(CSR_SET, 4, 12'h7FF, 0),
        alu_ri(ALU_ADD, 5, 3, 32'd1), illegal(32'h0000_FFFF), alu_ri(ALU_ADD, 6, 5, 32'd1), fetch_fault(),
        alu_ri(ALU_ADD, 7, 6, 32'd1), load(ACCESS_WORD, 1'b0, 8, 0, 32'd6), alu_ri(ALU_ADD, 9, 7, 32'd1),
        store(ACCESS_WORD, 9, 0, FAULT_BASE), alu_ri(ALU_ADD, 10, 9, 32'd1)};
    system_program("exceptions", ops);
    start_program();
    run_until(pc_at(ops.size()), "exceptions");

    ops = '{alu_ri(ALU_ADD, 6, 0, 32'h5A), csr(CSR_WRITE, 5, ADDRESS_MSCRATCH, 6), csr(CSR_SET, 7, ADDRESS_MSCRATCH, 6),
        alu_ri(ALU_ADD, 8, 0, 32'h0F), csr(CSR_CLEAR, 9, ADDRESS_MSCRATCH, 8), csr(CSR_SET, 10, ADDRESS_MSCRATCH, 0),
        alu_rr(ALU_ADD, 11, 10, 6), csr(CSR_SET, 12, ADDRESS_MTVEC, 0)};
    system_program("csr", ops);
    start_program();
    run_until(pc_at(ops.size()), "csr");

    ops = '{alu_ri(ALU_ADD, 6, 0, 32'h5A), csr(CSR_SET, 5, ADDRESS_CYCLE, 0), csr(CSR_SET, 0, ADDRESS_CYCLE, 0),
        csr(CSR_WRITE, 5, ADDRESS_CYCLE, 6), csr(CSR_SET, 7, ADDRESS_MHARTID, 0), csr(CSR_CLEAR, 7, ADDRESS_MHARTID, 6),
        csr(CSR_WRITE, 0, ADDRESS_MCYCLE, 6), csr(CSR_SET, 8, 12'h7B0, 0), csr(CSR_WRITE, 0, ADDRESS_MHARTID, 0),
        alu_ri(ALU_ADD, 9, 6, 32'd1)};
    system_program("csr legality", ops);
    start_program();
    run_until(pc_at(ops.size()), "csr legality");

    // pc_at(0) jal x1 to pc_at(4) (predicted correctly); pc_at(4) jalr x0
    // back through x1 to pc_at(1) (predicted to pc_at(9): wrong target);
    // pc_at(1) beq not taken but predicted taken; pc_at(2) jal past the
    // callee to pc_at(5).
    ops = '{jal(1, 32'd16), cond_branch(CONDITION_NE, 0, 0, 32'd12), jal(0, 32'd12), alu_ri(ALU_ADD, 2, 0, 32'd1),
        jalr(0, 1, 32'd0), alu_ri(ALU_ADD, 3, 0, 32'd2)};
    system_program("branches", ops);
    predicted_target[pc_at(0)] = pc_at(4);
    predicted_target[pc_at(4)] = pc_at(9);
    predicted_target[pc_at(1)] = pc_at(4);
    op = program_memory[pc_at(4)];
    op.is_return = 1'b1;
    place(pc_at(4), op);
    start_program();
    run_until(pc_at(ops.size()), "branches");

    ops = '{alu_ri(ALU_ADD, 1, 0, 32'd1), no_cost(KIND_ECALL), alu_ri(ALU_ADD, 2, 1, 32'd1)};
    system_program("forced branches", ops);
    predicted_target[pc_at(1)] = HANDLER_BASE;
    predicted_target[HANDLER_MRET] = pc_at(2);
    start_program();
    run_until(pc_at(ops.size()), "forced branches");
    expect_branch("forced branches ECALL", pc_at(1), BRANCH_UNPREDICTED);
    expect_branch("forced branches MRET", HANDLER_MRET, BRANCH_UNPREDICTED);

    ops = {};
    counting_loop(ops, 40);
    system_program("interrupt", ops);
    predicted_target[pc_at(3)] = pc_at(2);
    start_program();
    irq_level_at = cycle + 60;
    run_until(pc_at(ops.size()), "interrupt", 1'b1, 40);
    if (interrupt_records != 1) begin
        $error("execute_tb: interrupt: %0d interrupt entries, expected 1", interrupt_records);
        errors++;
    end

    full_interrupts = 0;
    // Outlasts the two ADDIs, the loads of holder 1 and a buffer of adds.
    latency = EXECUTE_INPUT_BUFFER + INT_OP_LAT + LSQ_CAPACITY + MEM_OP_LAT + 9;
    for (int holder = 0; holder < (M_EXTENSION ? 3 : 2); holder++) begin
        for (int offset = 5; offset < 2 * latency + 5; offset++) begin
            ops = '{alu_ri(ALU_ADD, 1, 0, 32'd7), alu_ri(ALU_ADD, 2, 1, 32'd1)};
            if (holder == 2) begin
                ops.push_back(divide(DIV_UNSIGNED, 3, 2, 1));
                ops.push_back(divide(REM_UNSIGNED, 3, 2, 1));
            end
            else begin
                ops.push_back(load(ACCESS_WORD, 1'b0, 3, 0, 32'd16));
            end
            if (holder == 1) begin
                for (int i = 0; i < LSQ_CAPACITY + MEM_OP_LAT; i++) begin
                    ops.push_back(load(ACCESS_WORD, 1'b0, 8, 0, 32'd20));
                end
            end
            for (int i = 0; i < WIDTH * latency; i++) begin
                ops.push_back(alu_ri(ALU_ADD, 4 + i % 4, 3, word_t'(i)));
            end
            system_program("interrupt with a full buffer", ops);
            mem_latency = latency;
            start_program();
            irq_level_at = cycle + offset;
            run_until(pc_at(ops.size()), $sformatf("interrupt with a full buffer %0d.%0d", holder, offset));
        end
    end
    $display("execute_tb: interrupt with a full buffer: %0d taken with a full input buffer", full_interrupts);
    if (full_interrupts < 10) begin
        $error("execute_tb: interrupt with a full buffer: %0d interrupts found it full, expected at least 10",
            full_interrupts);
        errors++;
    end

    wrong_stream_interrupts = 0;
    wrong_path = WIDTH * (2 * INT_OP_LAT + 3); // groups still arrive as the branch, which waits for an ADDI, commits
    for (int offset = 20; offset < 20 + 8 * INT_OP_LAT; offset++) begin // more than one iteration of the loop
        ops = {};
        counting_loop(ops, 8);
        for (int i = 0; i < wrong_path; i++) begin
            ops.push_back(alu_ri(ALU_ADD, 4 + i % 4, 1, word_t'(i)));
        end
        system_program("interrupt at a redirect", ops);
        start_program();
        irq_level_at = cycle + offset;
        run_until(pc_at(ops.size()), $sformatf("interrupt at a redirect %0d", offset), 1'b1, 8);
    end
    $display("execute_tb: interrupt at a redirect: %0d beside a group of the old stream", wrong_stream_interrupts);
    if (wrong_stream_interrupts == 0) begin
        $error("execute_tb: interrupt at a redirect: none was taken beside a group of the old stream");
        errors++;
    end

    ops = '{alu_ri(ALU_ADD, 1, 0, 32'd1), no_cost(KIND_WFI), alu_ri(ALU_ADD, 2, 1, 32'd1), no_cost(KIND_WFI),
        alu_ri(ALU_ADD, 3, 2, 32'd1)};
    system_program("wfi", ops);
    start_program();
    // Each WFI sleeps once the ADDI ahead of it has left. The wake allows 37
    // cycles beside the first ADDI's latency for that, and the interrupt 94
    // beside those of two.
    irq_wake_at = cycle + INT_OP_LAT + 37;
    irq_level_at = cycle + 2 * INT_OP_LAT + 94;
    run_until(pc_at(ops.size()), "wfi");
    if (interrupt_records != 1) begin
        $error("execute_tb: wfi: %0d interrupt entries, expected 1", interrupt_records);
        errors++;
    end

    ops = '{alu_ri(ALU_ADD, 1, 0, 32'h77), store(ACCESS_WORD, 1, 0, 32'd256), no_cost(KIND_FENCE),
        load(ACCESS_WORD, 1'b0, 2, 0, 32'd256), alu_ri(ALU_ADD, 3, 2, 32'd1), no_cost(KIND_FENCE_I),
        load(ACCESS_BYTE, 1'b1, 4, 0, 32'd256), alu_rr(ALU_ADD, 5, 4, 3)};
    system_program("fence", ops);
    start_program();
    run_until(pc_at(ops.size()), "fence");

    ops = '{load(ACCESS_WORD, 1'b0, 1, 0, 32'd16)};
    for (int i = 0; i < INFLIGHT_DEPTH + 8; i++) begin
        ops.push_back(no_cost(KIND_FENCE));
    end
    ops.push_back(alu_ri(ALU_ADD, 2, 1, 32'd1));
    system_program("full in-flight queue", ops);
    mem_latency = INFLIGHT_DEPTH + 35;
    start_program();
    run_until(pc_at(ops.size()), "full in-flight queue");
    if (most_in_flight != INFLIGHT_DEPTH) begin
        $error("execute_tb: full in-flight queue: at most %0d micro-ops in flight, expected %0d", most_in_flight,
            INFLIGHT_DEPTH);
        errors++;
    end

    pair_outcomes = '{default: '0};
    for (int fault = 0; fault < 2; fault++) begin
        for (int lead = 0; lead < 4; lead++) begin
            ops = '{alu_ri(ALU_ADD, 6, 0, 32'h5A), alu_ri(ALU_ADD, 8, 0, 32'h33)};
            for (int i = 0; i < lead; i++) begin
                ops.push_back(alu_ri(ALU_ADD, 10 + i, 0, word_t'(i)));
            end
            ops.push_back(csr(CSR_WRITE, 0, ADDRESS_MSCRATCH, 8));
            ops.push_back(no_cost(KIND_FENCE));
            ops.push_back(store(ACCESS_WORD, 6, 0, fault != 0 ? FAULT_BASE : 32'd128));
            ops.push_back(csr(CSR_WRITE, 7, ADDRESS_MSCRATCH, 6));
            ops.push_back(csr(CSR_SET, 9, ADDRESS_MSCRATCH, 0));
            system_program("store and csr", ops);
            start_program();
            run_until(pc_at(ops.size()), $sformatf("store and csr %0d.%0d", fault, lead));
        end
    end
    for (int fault = 0; fault < 2; fault++) begin
        if (pair_outcomes[fault] != 2'b11 && (EXECUTE_INPUT_BUFFER > 1 || pair_outcomes[fault] == '0)) begin
            $error("execute_tb: store and csr: the pair met with fault %0d at tag parities %b, expected %s", fault,
                pair_outcomes[fault], EXECUTE_INPUT_BUFFER > 1 ? "both" : "one");
            errors++;
        end
    end

    ops = '{alu_ri(ALU_ADD, 1, 0, 32'd1), no_cost(KIND_WFI), alu_ri(ALU_ADD, 2, 1, 32'd1)};
    system_program("halt", ops);
    terminal_wfi = 1'b1;
    start_program();
    run_until(pc_at(ops.size()), "halt");
    if (halts_seen != 1 || records_seen != 2) begin
        $error("execute_tb: halt: %0d records, %0d halts; expected 2 records ending in one halt", records_seen,
            halts_seen);
        errors++;
    end
endtask
