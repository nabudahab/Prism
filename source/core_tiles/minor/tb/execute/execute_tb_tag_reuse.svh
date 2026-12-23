// tag_reuse case of execute_tb: a FENCE and a load behind it that issue in the
// cycle in which the oldest micro-ops of a full in-flight queue retire, so that
// they take the next tags while the retiring ones still hold theirs.
//
// Program: lead ADDIs, lw x1, addi x5, fences FENCEs, lw x6 through x5. The
// D-cache outlasts the issue of the FENCEs, which fill the in-flight queue
// behind the waiting load. lead = 0 and 1 give the first retiring tag either
// parity, and fences runs over every count from INFLIGHT_DEPTH - 4 to
// INFLIGHT_DEPTH + 4, so the last FENCE and the second load issue into every
// state of the queue around full.
// Checked in every run: the second load enters the memory unit no earlier than
// the youngest FENCE commits, and the commit records. Some run must issue the
// second load into a full queue. With COMMIT_LIMIT and ISSUE_LIMIT 2 and more
// than one input-buffer slot a run must issue it there together with the last
// FENCE for either tag parity of the FENCE.
// Run: make sim source/core_tiles/minor/core.toml BENCH=execute_tb
localparam word_t TARGET_ADDRESS = 32'd32; // of the second load

task automatic run_tag_reuse();
    uop_t ops [$];
    string name;
    word_t fence_pc; // the youngest FENCE
    word_t load_pc; // the second load
    int into_full; // runs in which it issued with the queue full
    int together [2]; // and in the cycle of the youngest FENCE, by the parity of its tag

    into_full = 0;
    together = '{default: 0};
    for (int lead = 0; lead < 2; lead++) begin
        for (int fences = INFLIGHT_DEPTH - 4; fences <= INFLIGHT_DEPTH + 4; fences++) begin
            ops = {};
            for (int i = 0; i < lead; i++) begin
                ops.push_back(alu_ri(ALU_ADD, 10 + i, 0, word_t'(i)));
            end
            ops.push_back(load(ACCESS_WORD, 1'b0, 1, 0, 32'd16));
            ops.push_back(alu_ri(ALU_ADD, 5, 0, TARGET_ADDRESS));
            for (int i = 0; i < fences; i++) begin
                ops.push_back(no_cost(KIND_FENCE));
            end
            fence_pc = pc_at(ops.size() - 1);
            load_pc = pc_at(ops.size());
            ops.push_back(load(ACCESS_WORD, 1'b0, 6, 5, 32'd0));

            clear_program();
            foreach (ops[i]) begin
                place(pc_at(i), ops[i]);
            end
            mem_latency = INFLIGHT_DEPTH + 55;
            start_program();
            name = $sformatf("tag reuse %0d.%0d", lead, fences);
            run_until(pc_at(ops.size()), name);
            expect_request_after(name, TARGET_ADDRESS, fence_pc);
            if (issue_count[load_pc] == INFLIGHT_DEPTH) begin
                into_full++;
                if (issue_cycle[load_pc] == issue_cycle[fence_pc]) begin
                    together[issue_tag[fence_pc][0]]++;
                end
            end
        end
    end
    expect_coverage("tag reuse, load issued into a full queue", into_full, 1'b1, "");
    for (int parity = 0; parity < 2; parity++) begin
        expect_coverage($sformatf("tag reuse, with the youngest FENCE at parity %0d", parity), together[parity],
            EXECUTE_INPUT_BUFFER > 1 && ISSUE_LIMIT == 2 && COMMIT_LIMIT == 2,
            "two input-buffer slots, and ISSUE_LIMIT and COMMIT_LIMIT 2");
    end
endtask
