// squash case of lsq_tb: wrong-stream loads.
//   sent second: a load sent second in its cycle waits behind a held cache
//     access while its stream is dropped.
//   Labels: ALU 0, store 1, branch 2, load 3 (stale), load 4 (next stream).
//   The store commits with the ALU micro-op in s and holds the cache port for
//   SLOW_WRITE + 1 cycles from s+1. In s+1 the buffer sends the store and the
//   stale load is pushed and sent second. The branch changes the stream while
//   the store is still on the port; load 4 is issued on the next stream.
//   The stale load reads the cache in the cycle after the store's hit, is
//   discarded once in the next cycle and puts nothing on result. Execute
//   pushes nothing while its head waits in the LSQ, so load 4 is pushed in the
//   discard cycle, and reads and commits with a first send's timing. The
//   fixture checks load 4's value and that no result belongs to a dropped
//   stream.
//   together (two transfers entries or more): two loads complete behind a slow
//     branch, 10. In the cycle after the branch commits, both leave, whatever
//     the number of commits per cycle.
//   between (two transfers entries or more): a stale load 21, ALU micro-op 22
//     and store 23 follow the slow branch 20, and load 24 of the next stream
//     waits for the stale load's answer. All three leave in the cycle of that
//     answer, and load 24 is pushed in it before the ALU micro-op leaves, so
//     the stale store still holds its entry: the load reads a cycle later than
//     a first send does.
//   waiting (REQUESTS=1, TRANSFERS=2 and two commits per cycle): stale loads 31
//     and 32 fill the transfers queue behind a slow cache read and stale load 33
//     waits in the requests queue, so store 34 of the next stream cannot enter.
//     The two leave when the read ends; in the next cycle step drops load 33 and
//     the store is pushed and commits, as in gem5's commit loop.
// Included by lsq_tb_fixture (lsq_tb.sv) with CASE="squash".
// Run: make sim source/core_tiles/minor/core.toml BENCH=lsq_tb
initial begin : run_case
    localparam int SLOW_WRITE = 10;
    int store_done; // cycle of the store's hit
    int stale_read;

    start_case(2000);
    slow_write_address = RAM + 32'd4;
    slow_write_cycles = SLOW_WRITE;
    pending_ops.push_back(make_op(OP_ALU, 0, '0, ACCESS_WORD, 1'b0, '0, 6, -1));
    pending_ops.push_back(make_op(OP_STORE, 1, RAM + 32'd4, ACCESS_WORD, 1'b0, 32'h31323334, 0, -1));
    pending_ops.push_back(make_op(OP_BRANCH, 2, '0, ACCESS_WORD, 1'b0, '0, 8, -1));
    // Depends on the store, two micro-ops back, so it is pushed after the
    // store commits.
    pending_ops.push_back(make_op(OP_LOAD, 3, RAM + 32'd8, ACCESS_WORD, 1'b0, '0, 0, 2));
    while (push_at.exists(3) == 0) begin
        @(posedge clk);
        #2;
    end
    check(push_at[3] == commit_at[1] + 1 && cycle == push_at[3] + 1,
        $sformatf("squash: store committed %0d, load pushed %0d", commit_at[1], push_at[3]));
    check(dut.transfer_valid[0] && dut.port.buffered && dut.queued.valid && !dut.queued.buffered,
        "squash: the load does not wait behind the store's access");
    while (commit_at.exists(2) == 0) begin
        @(posedge clk);
        #2;
    end
    check(dcache.write_enable && !dcache.hit && dut.transfer_valid[0] && dut.queued.valid,
        "squash: the stream changed after the store left the port");
    pending_ops.push_back(make_op(OP_LOAD, 4, RAM + 32'd12, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();
    store_done = first_write_at[RAM + 32'd4] + SLOW_WRITE;
    stale_read = first_read_at[RAM + 32'd8];
    check(stale_read == store_done + 1,
        $sformatf("squash: store done %0d, stale load read %0d", store_done, stale_read));
    check(discarded_ops == 1 && discard_at.exists(3) != 0 && commit_at.exists(3) == 0,
        $sformatf("squash: %0d discards, the stale load's among them %0d", discarded_ops, discard_at.exists(3)));
    check(discard_at[3] == stale_read + 1,
        $sformatf("squash: stale load read %0d, discarded %0d", stale_read, discard_at[3]));
    check(result_at.exists(3) == 0 && result_at.exists(4) != 0 && results_seen == 1,
        $sformatf("squash: %0d results, one for the next stream's load expected", results_seen));
    check(push_at[4] == discard_at[3] && first_read_at[RAM + 32'd12] == push_at[4] + 1 &&
        commit_at[4] == push_at[4] + 2,
        $sformatf("squash: stale load discarded %0d, next load pushed %0d read %0d committed %0d", discard_at[3],
        push_at[4], first_read_at[RAM + 32'd12], commit_at[4]));

    if (TRANSFERS >= 2) begin
        pending_ops.push_back(make_op(OP_BRANCH, 10, '0, ACCESS_WORD, 1'b0, '0, 12, -1));
        pending_ops.push_back(make_op(OP_LOAD, 11, RAM + 32'd16, ACCESS_WORD, 1'b0, '0, 0, -1));
        pending_ops.push_back(make_op(OP_LOAD, 12, RAM + 32'd20, ACCESS_WORD, 1'b0, '0, 0, -1));
        run_to_drain();
        check(discard_at[11] == commit_at[10] + 1 && discard_at[12] == discard_at[11] && bulk_drops == 1,
            $sformatf("squash: branch committed %0d, loads discarded %0d %0d", commit_at[10], discard_at[11],
            discard_at[12]));
    end
    else begin
        $display("SKIP lsq_tb trial %0d squash, together: needs TRANSFERS >= 2, has %0d", TRIAL, TRANSFERS);
    end

    if (TRANSFERS >= 2) begin
        slow_read_address = RAM + 32'd24;
        slow_read_cycles = 30;
        pending_ops.push_back(make_op(OP_BRANCH, 20, '0, ACCESS_WORD, 1'b0, '0, 12, -1));
        pending_ops.push_back(make_op(OP_LOAD, 21, RAM + 32'd24, ACCESS_WORD, 1'b0, '0, 0, -1));
        pending_ops.push_back(make_op(OP_ALU, 22, '0, ACCESS_WORD, 1'b0, '0, 1, -1));
        pending_ops.push_back(make_op(OP_STORE, 23, RAM + 32'd28, ACCESS_WORD, 1'b0, 32'h35363738, 0, -1));
        while (commit_at.exists(20) == 0) begin
            @(posedge clk);
            #2;
        end
        pending_ops.push_back(make_op(OP_LOAD, 24, RAM + 32'd12, ACCESS_WORD, 1'b0, '0, 0, -1));
        first_read_at.delete(RAM + 32'd12);
        run_to_drain();
        check(discard_at[23] == discard_at[21] && push_at[24] == discard_at[21] && pushes_between == 1,
            $sformatf("squash: stale load discarded %0d, store %0d, next load pushed %0d, %0d pushes ahead of a discard",
            discard_at[21], discard_at[23], push_at[24], pushes_between));
        check(first_read_at[RAM + 32'd12] == push_at[24] + 2 && commit_at[24] == push_at[24] + 3,
            $sformatf("squash: load pushed %0d behind a stale store, read %0d, committed %0d", push_at[24],
            first_read_at[RAM + 32'd12], commit_at[24]));
    end
    else begin
        $display("SKIP lsq_tb trial %0d squash, between: needs TRANSFERS >= 2, has %0d", TRIAL, TRANSFERS);
    end

    if (REQUESTS == 1 && TRANSFERS == 2 && COMMITS >= 2) begin
        slow_read_address = RAM + 32'd36;
        slow_read_cycles = 40;
        pending_ops.push_back(make_op(OP_BRANCH, 30, '0, ACCESS_WORD, 1'b0, '0, 12, -1));
        pending_ops.push_back(make_op(OP_LOAD, 31, RAM + 32'd36, ACCESS_WORD, 1'b0, '0, 0, -1));
        pending_ops.push_back(make_op(OP_LOAD, 32, RAM + 32'd16, ACCESS_WORD, 1'b0, '0, 0, -1));
        pending_ops.push_back(make_op(OP_LOAD, 33, RAM + 32'd20, ACCESS_WORD, 1'b0, '0, 0, -1));
        while (commit_at.exists(30) == 0) begin
            @(posedge clk);
            #2;
        end
        pending_ops.push_back(make_op(OP_STORE, 34, RAM + 32'd44, ACCESS_WORD, 1'b0, 32'h393a3b3c, 0, -1));
        run_to_drain();
        check(discard_at[33] == discard_at[31] + 1 && push_at[34] == discard_at[33] && commit_at[34] == push_at[34],
            $sformatf("squash: stale loads discarded %0d %0d %0d, store pushed %0d committed %0d", discard_at[31],
            discard_at[32], discard_at[33], push_at[34], commit_at[34]));
    end
    else begin
        $display("SKIP lsq_tb trial %0d squash, waiting: needs REQUESTS=1 TRANSFERS=2 COMMITS>=2, has %0d %0d %0d",
            TRIAL, REQUESTS, TRANSFERS, COMMITS);
    end
    finish_case();
end
