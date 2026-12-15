// squash case of lsq_tb: a load sent second in its cycle waits behind a held
// cache access while its stream is dropped.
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
    check(dut.transfer_valid[0] && dut.status[0].second_send && !dut.status[0].probed,
        "squash: the load is not a second send waiting for its probe");
    while (commit_at.exists(2) == 0) begin
        @(posedge clk);
        #2;
    end
    check(dcache.write_enable && !dcache.hit && dut.transfer_valid[0] && !dut.status[0].probed,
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
    finish_case();
end
