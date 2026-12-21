// timing case of lsq_tb: directed programs with every cache access hitting,
// checked against gem5 MinorCPU's LSQ timing with a two-cycle D-cache hit.
// Cycles count from the push, the cycle the execute model presents the
// request. The cycles below are for two commits per cycle. With one (COMMITS),
// a pop ends the commit loop, so a push that follows it happens a cycle later,
// and a store behind an ALU micro-op commits a cycle after it; the checks add
// those cycles through SCALAR.
//   loads: three independent loads at the head: each is probed in its push
//     cycle G, enabled and on result in G+1, committed in G+2, and the next
//     load is pushed in that commit cycle.
//   store-load: a store then a load of the same word: the store commits
//     through immediate in its push cycle s, the buffer sends it in s+1 (gem5's
//     store buffer steps before commit) and it is written in s+2; the load is pushed one cycle later and commits in its push cycle
//     (FORWARD_LAT 0) or the next (1) with the store's data, which is on
//     result in that commit cycle for FORWARD_LAT 1 only; the store's slot
//     frees, and drained rises, three cycles after the store commits.
//   waiting load: the same pair behind a slow ALU micro-op. The load waits in
//     the requests queue until the store commits in s; step places it in s+1,
//     where it commits (FORWARD_LAT 0), or a cycle later (1). Its value is on
//     result in the first cycle of its wait (0), or in its commit cycle (1).
//   store burst: BUFFER_SLOTS+3 stores to separate words, one push per cycle:
//     with three or more slots each commits in its push cycle; with fewer, a
//     store waits for gem5's slot release three cycles after its commit
//     (offsets 0 1 3 4 6 ... with two slots, 0 3 6 ... with one).
//   partial: a byte store then a word load of its word: the load waits until
//     the store's slot frees and commits five cycles after the store.
//   youngest store (two or more slots): a word and a byte store of one word,
//     in both orders, then a load of the word. The byte store last makes the
//     load wait; the word store last supplies it. Each round starts the pair
//     one slot later in the store buffer and takes the same cycles.
//   push order (request_first): an ALU micro-op heads a store waiting in the
//     transfers queue, and a load to another word is pushed in the cycle the
//     ALU micro-op commits. gem5's commit loop pushes the load before it pops
//     the store, so the load waits for the store and is sent a cycle later
//     (ALU issued at 0: pushed 3, sent 4, commits 6). With the ALU micro-op
//     one cycle faster the store is popped before the push and the load is
//     sent in its push cycle. With the transfers queue full of completed
//     loads, where the execute model has tags for them (FULL_QUEUE_OPS), a
//     store pushed before the pop waits in the requests queue.
//   retry then store: an ALU micro-op, a store to A, a load of B pushed in
//     the store's commit cycle s and a load of A (word and byte-store
//     variants). In s+1 step retries the load of B, the cycle's first send,
//     and sends the store second, so B commits at s+3 and the store's slot
//     frees at s+4, one cycle after the first-send timing. The load of A,
//     pushed at s+3, forwards the word store and commits at s+4, or waits for
//     the byte store's slot and commits at s+6.
//   store then load: a store commits through immediate in its push cycle s;
//     in s+1 the buffer sends it and a load of another word is pushed and
//     sent second, so the load commits at s+4, not s+3, and the store's slot
//     frees at s+3.
//   two loads (REQUESTS=1, TRANSFERS=2 and two commits per cycle, which the
//     pop and the push in one cycle need):
//     behind a slow ALU micro-op four loads fill the transfers queue and the
//     requests head; after the first two commit, step retries the third and
//     execute pushes the fourth in the same cycle G. The port probes them in
//     G and G+1; they commit in G+2 and G+3.
//   repeated forwarding: loads covered by a buffered store, one per cycle,
//     leave the probe to that store, which reaches the cache before the last
//     load commits.
// Included by lsq_tb_fixture (lsq_tb.sv) with CASE="timing".
// Run: make sim source/core_tiles/minor/core.toml BENCH=lsq_tb
// Micro-ops in flight when a store meets a transfers queue full of loads: an
// ALU micro-op, the loads, another ALU micro-op and the store.
localparam int FULL_QUEUE_OPS = TRANSFERS + 3;
localparam int SCALAR = COMMITS == 1 ? 1 : 0;

initial begin : run_case
    int burst;
    int offset;
    int store_commit;

    start_case(20000);
    pending_ops.push_back(make_op(OP_LOAD, 0, RAM + 32'd0, ACCESS_WORD, 1'b0, '0, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 1, RAM + 32'd6, ACCESS_HALF, 1'b0, '0, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 2, RAM + 32'd9, ACCESS_BYTE, 1'b1, '0, 0, -1));
    run_to_drain();
    for (int k = 0; k < 3; k++) begin
        check(commit_at[k] == push_at[k] + 2, $sformatf("loads: load %0d pushed %0d committed %0d", k, push_at[k],
            commit_at[k]));
        check(result_at.exists(k) != 0 && result_at[k] == push_at[k] + 1, $sformatf("loads: load %0d result cycle", k));
        if (k > 0) begin
            check(push_at[k] == commit_at[k - 1] + SCALAR,
                $sformatf("loads: load %0d pushed %0d, older committed %0d", k, push_at[k], commit_at[k - 1]));
        end
    end
    check(first_read_at[RAM + 32'd6] == push_at[1] + 1, "loads: second load not enabled after its push cycle");

    pending_ops.push_back(make_op(OP_STORE, 3, RAM + 32'd16, ACCESS_WORD, 1'b0, 32'h89abcdef, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 4, RAM + 32'd16, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();
    check(immediate_at[3] && commit_at[3] == push_at[3], "store-load: store does not commit in its push cycle");
    check(first_write_at[RAM + 32'd16] == push_at[3] + 2, $sformatf("store-load: store committed %0d, written %0d",
        push_at[3], first_write_at[RAM + 32'd16]));
    check(push_at[4] == push_at[3] + 1, "store-load: load not pushed the cycle after the store");
    check(commit_at[4] == push_at[4] + FORWARD_LAT && immediate_at[4] == (FORWARD_LAT == 0),
        $sformatf("store-load: load pushed %0d committed %0d", push_at[4], commit_at[4]));
    check(value_at[4] == 32'h89abcdef, "store-load: load did not take the store's data");
    check(result_at.exists(4) == FORWARD_LAT, "store-load: result driven for FORWARD_LAT 0 or missing for 1");
    if (FORWARD_LAT == 1) begin
        check(result_at[4] == push_at[4] + 1, $sformatf("store-load: load pushed %0d, result %0d", push_at[4],
            result_at[4]));
    end
    check(drained_since == commit_at[3] + 3, $sformatf("store-load: store committed %0d, slot free %0d",
        commit_at[3], drained_since));

    pending_ops.push_back(make_op(OP_ALU, -1, '0, ACCESS_WORD, 1'b0, '0, 8, -1));
    pending_ops.push_back(make_op(OP_STORE, 5, RAM + 32'd20, ACCESS_WORD, 1'b0, 32'h76543210, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 6, RAM + 32'd20, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();
    check(push_at[6] < commit_at[5] && commit_at[6] == commit_at[5] + 1 + FORWARD_LAT &&
        value_at[6] == 32'h76543210, $sformatf("waiting load: pushed %0d, store committed %0d, load %0d with %08x",
        push_at[6], commit_at[5], commit_at[6], value_at[6]));
    check(result_at.exists(6) != 0 && result_at[6] == (FORWARD_LAT == 0 ? push_at[6] + 1 : commit_at[6]),
        $sformatf("waiting load: pushed %0d, committed %0d, on result %0d", push_at[6], commit_at[6], result_at[6]));

    burst = BUFFER_SLOTS + 3;
    for (int k = 0; k < burst; k++) begin
        pending_ops.push_back(make_op(OP_STORE, 10 + k, RAM + 32'd32 + word_t'(4 * (k % 8)), ACCESS_WORD, 1'b0,
            32'($urandom), 0, -1));
    end
    run_to_drain();
    for (int k = 0; k < burst; k++) begin
        offset = BUFFER_SLOTS >= 3 ? k : (k / BUFFER_SLOTS) * 3 + k % BUFFER_SLOTS;
        check(commit_at[10 + k] == commit_at[10] + offset,
            $sformatf("store burst: store %0d committed %0d, expected %0d", k, commit_at[10 + k],
            commit_at[10] + offset));
    end
    check(drained_since == commit_at[10 + burst - 1] + 3, "store burst: last slot frees late");

    pending_ops.push_back(make_op(OP_STORE, 20, RAM + 32'd41, ACCESS_BYTE, 1'b0, 32'h5a, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 21, RAM + 32'd40, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();
    check(commit_at[21] == commit_at[20] + 5, $sformatf("partial: store committed %0d, load %0d", commit_at[20],
        commit_at[21]));

    if (BUFFER_SLOTS >= 2) begin
        for (int variant = 0; variant < 2; variant++) begin
            int wait_cycles;
            for (int start = 0; start < BUFFER_SLOTS; start++) begin
                // BUFFER_SLOTS + 1 stores per round move the pair to every slot.
                for (int k = 0; k < BUFFER_SLOTS - 1; k++) begin
                    pending_ops.push_back(make_op(OP_STORE, -1, RAM + 32'd0, ACCESS_WORD, 1'b0, 32'($urandom), 0, -1));
                end
                run_to_drain();
                pending_ops.push_back(make_op(OP_STORE, 150, RAM + 32'd16, variant == 0 ? ACCESS_WORD : ACCESS_BYTE,
                    1'b0, 32'($urandom), 0, -1));
                pending_ops.push_back(make_op(OP_STORE, 151, RAM + 32'd16, variant == 0 ? ACCESS_BYTE : ACCESS_WORD,
                    1'b0, 32'($urandom), 0, -1));
                pending_ops.push_back(make_op(OP_LOAD, 152, RAM + 32'd16, ACCESS_WORD, 1'b0, '0, 0, -1));
                run_to_drain();
                if (start == 0) begin
                    wait_cycles = commit_at[152] - commit_at[151];
                end
                check(commit_at[152] == commit_at[151] + wait_cycles,
                    $sformatf("youngest store %0d, round %0d: load waited %0d cycles, %0d in round 0", variant, start,
                    commit_at[152] - commit_at[151], wait_cycles));
            end
        end
    end
    else begin
        $display("SKIP lsq_tb trial %0d timing, youngest store: needs BUFFER_SLOTS >= 2, has %0d", TRIAL, BUFFER_SLOTS);
    end

    pending_ops.push_back(make_op(OP_ALU, 60, '0, ACCESS_WORD, 1'b0, '0, 3, -1));
    pending_ops.push_back(make_op(OP_STORE, 61, RAM + 32'd20, ACCESS_WORD, 1'b0, 32'h01020304, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 62, RAM + 32'd24, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();
    check(push_at[62] == commit_at[60] && commit_at[61] == commit_at[60] + SCALAR,
        $sformatf("push order: load pushed %0d, ALU and store committed %0d %0d", push_at[62], commit_at[60],
        commit_at[61]));
    check(first_read_at[RAM + 32'd24] == push_at[62] + 2 + SCALAR &&
        commit_at[62] == push_at[62] + 3 + SCALAR,
        $sformatf("push order: load pushed before the store's pop at %0d, enabled %0d, committed %0d", push_at[62],
        first_read_at[RAM + 32'd24], commit_at[62]));

    pending_ops.push_back(make_op(OP_ALU, 63, '0, ACCESS_WORD, 1'b0, '0, 2, -1));
    pending_ops.push_back(make_op(OP_STORE, 64, RAM + 32'd28, ACCESS_WORD, 1'b0, 32'h05060708, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 65, RAM + 32'd12, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();
    // With one commit per cycle the store is the first send of the load's push
    // cycle, so the load is the second and reads and commits a cycle later.
    check(push_at[65] == commit_at[64] + SCALAR && first_read_at[RAM + 32'd12] == push_at[65] + 1 + SCALAR &&
        commit_at[65] == push_at[65] + 2 + SCALAR,
        $sformatf("push order: load pushed after the store's pop at %0d, enabled %0d, committed %0d", push_at[65],
        first_read_at[RAM + 32'd12], commit_at[65]));

    if (FULL_QUEUE_OPS <= MODEL_DEPTH) begin
        pending_ops.push_back(make_op(OP_ALU, 66, '0, ACCESS_WORD, 1'b0, '0, 3 + TRANSFERS, -1));
        for (int k = 0; k < TRANSFERS; k++) begin
            pending_ops.push_back(make_op(OP_LOAD, -1, RAM + word_t'(4 * (k % 8)), ACCESS_WORD, 1'b0, '0, 0, -1));
        end
        pending_ops.push_back(make_op(OP_ALU, 69, '0, ACCESS_WORD, 1'b0, '0, 1, -1));
        pending_ops.push_back(make_op(OP_STORE, 70, RAM + 32'd36, ACCESS_WORD, 1'b0, 32'h090a0b0c, 0, -1));
        run_to_drain();
        check(push_at[70] == commit_at[66] && transfer_count_at[push_at[70]] == TRANSFERS,
            $sformatf("push order: store pushed %0d, ALU committed %0d, %0d transfers queued, expected %0d",
            push_at[70], commit_at[66], transfer_count_at[push_at[70]], TRANSFERS));
        check(request_count_at[push_at[70] + 1] == 1,
            $sformatf("push order: store pushed %0d into a full transfers queue left the requests queue", push_at[70]));
    end
    else begin
        $display("SKIP lsq_tb trial %0d timing, full transfers queue: needs %0d tags for TRANSFERS=%0d, has %0d", TRIAL,
            FULL_QUEUE_OPS, TRANSFERS, MODEL_DEPTH);
    end

    for (int variant = 0; variant < 2; variant++) begin
        int first;
        first = 90 + 4 * variant;
        pending_ops.push_back(make_op(OP_ALU, first, '0, ACCESS_WORD, 1'b0, '0, 3, -1));
        pending_ops.push_back(make_op(OP_STORE, first + 1, RAM + 32'd52, variant == 0 ? ACCESS_WORD : ACCESS_BYTE,
            1'b0, 32'h0d0e0f10, 0, -1));
        pending_ops.push_back(make_op(OP_LOAD, first + 2, RAM + 32'd56, ACCESS_WORD, 1'b0, '0, 0, -1));
        pending_ops.push_back(make_op(OP_LOAD, first + 3, RAM + 32'd52, ACCESS_WORD, 1'b0, '0, 0, -1));
        run_to_drain();
        store_commit = commit_at[first + 1];
        // With one commit per cycle the load of A is pushed at s+4, when the
        // store's slot is free, and reads the cache in both variants.
        check(push_at[first + 2] == store_commit - SCALAR && commit_at[first + 2] == store_commit + 3 &&
            push_at[first + 3] == commit_at[first + 2] + SCALAR &&
            commit_at[first + 3] == commit_at[first + 2] + (variant == 1 || SCALAR == 1 ? 3 : 1),
            $sformatf("retry then store %0d: store committed %0d, loads pushed %0d %0d, committed %0d %0d", variant,
            store_commit, push_at[first + 2], push_at[first + 3], commit_at[first + 2], commit_at[first + 3]));
        check(buffer_count_at[store_commit + 3] == 1 && buffer_count_at[store_commit + 4] == 0,
            $sformatf("retry then store %0d: store committed %0d, slot not freed 4 cycles later", variant,
            store_commit));
    end

    pending_ops.push_back(make_op(OP_STORE, 140, RAM + 32'd44, ACCESS_WORD, 1'b0, 32'h2e2f3031, 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 141, RAM + 32'd48, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();
    check(immediate_at[140] && push_at[141] == commit_at[140] + 1 && commit_at[141] == push_at[141] + 3,
        $sformatf("store then load: store committed %0d, load pushed %0d, committed %0d", commit_at[140],
        push_at[141], commit_at[141]));
    check(buffer_count_at[commit_at[140] + 2] == 1 && buffer_count_at[commit_at[140] + 3] == 0,
        $sformatf("store then load: store committed %0d, slot not freed 3 cycles later", commit_at[140]));

    if (REQUESTS == 1 && TRANSFERS == 2 && COMMITS >= 2) begin
        int retry;
        pending_ops.push_back(make_op(OP_ALU, 130, '0, ACCESS_WORD, 1'b0, '0, 7, -1));
        for (int k = 0; k < 4; k++) begin
            pending_ops.push_back(make_op(OP_LOAD, 131 + k, RAM + word_t'(4 * k), ACCESS_WORD, 1'b0, '0, 0, -1));
        end
        run_to_drain();
        retry = push_at[134];
        check(request_count_at[retry] == 1 && request_count_at[retry + 1] == 0 &&
            first_read_at[RAM + 32'd8] == retry + 1 && first_read_at[RAM + 32'd12] == retry + 2,
            $sformatf("two loads: the third load's retry and the fourth load's push are not both sent at %0d", retry));
        check(commit_at[133] == retry + 2 && commit_at[134] == retry + 3,
            $sformatf("two loads: sent at %0d, committed %0d %0d", retry, commit_at[133], commit_at[134]));
    end
    else begin
        $display("SKIP lsq_tb trial %0d timing, two loads: needs REQUESTS=1 TRANSFERS=2 COMMITS>=2, has %0d %0d %0d",
            TRIAL, REQUESTS, TRANSFERS, COMMITS);
    end

    pending_ops.push_back(make_op(OP_ALU, 100, '0, ACCESS_WORD, 1'b0, '0, 3, -1));
    pending_ops.push_back(make_op(OP_STORE, 101, RAM + 32'd60, ACCESS_WORD, 1'b0, 32'h11121314, 0, -1));
    for (int k = 0; k < 10; k++) begin
        pending_ops.push_back(make_op(OP_LOAD, 102 + k, RAM + 32'd60, ACCESS_WORD, 1'b0, '0, 0, -1));
    end
    run_to_drain();
    check(first_write_at.exists(RAM + 32'd60) != 0 && first_write_at[RAM + 32'd60] < commit_at[111],
        $sformatf("repeated forwarding: store written at %0d, last load committed %0d", first_write_at[RAM + 32'd60],
        commit_at[111]));
    finish_case();
end
