// pair case of lsq_tb: the store buffer sends two stores in one cycle.
//   Both memory places must be empty with two stores unsent. Labels: store A 0
//   to a line the cache faults, store Y 1, stores V 2 and W 3 (bytes 0 and 1 of
//   one word) and load Q 4 of their word. A's write waits SLOW_WRITE cycles
//   with Y behind it, so V and W wait in the buffer. A's loss holds them back
//   until it is reported, and the cache's own reports for several cycles after
//   the fault delay that report while Y leaves memory. In the cycle T after the
//   report the buffer sends V and W. V's slot frees at the end of T+1 and W's,
//   the second send, at the end of T+2. Q overlaps both partly, so its probe
//   comes in T+3, it reads in T+4 and commits in T+5.
// Needs four buffer slots, one for each store.
// Included by lsq_tb_fixture (lsq_tb.sv) with CASE="pair".
// Run: make sim source/core_tiles/minor/core.toml BENCH=lsq_tb
initial begin : run_case
    localparam int SLOW_WRITE = 8;
    int both_sent; // T

    start_case(2000);
    slow_write_address = FAULT_LINE + 32'd0;
    slow_write_cycles = SLOW_WRITE;
    reports_after_fault = 6;
    pending_ops.push_back(make_op(OP_STORE, 0, FAULT_LINE + 32'd0, ACCESS_WORD, 1'b0, 32'($urandom), 0, -1));
    pending_ops.push_back(make_op(OP_STORE, 1, RAM + 32'd4, ACCESS_WORD, 1'b0, 32'($urandom), 0, -1));
    pending_ops.push_back(make_op(OP_STORE, 2, RAM + 32'd12, ACCESS_BYTE, 1'b0, 32'($urandom), 0, -1));
    pending_ops.push_back(make_op(OP_STORE, 3, RAM + 32'd13, ACCESS_BYTE, 1'b0, 32'($urandom), 0, -1));
    pending_ops.push_back(make_op(OP_LOAD, 4, RAM + 32'd12, ACCESS_WORD, 1'b0, '0, 0, -1));
    both_sent = 0;
    while (both_sent == 0 && cycle - case_start < 100) begin
        @(posedge clk);
        #2;
        if ($countones(dut.buffer_send) == 2) begin
            both_sent = cycle;
        end
    end
    check(both_sent != 0, $sformatf("pair: two stores never sent together: %s", queue_state()));
    check(lost_expected.size() == 0, "pair: the stores left before the loss was reported");
    run_to_drain();
    repeat (10) @(posedge clk);
    reports_after_fault = 0;
    check(buffer_count_at[both_sent + 1] == 2 && buffer_count_at[both_sent + 2] == 1 &&
        buffer_count_at[both_sent + 3] == 0,
        $sformatf("pair: %0d %0d %0d stores left 1, 2 and 3 cycles after the sends", buffer_count_at[both_sent + 1],
        buffer_count_at[both_sent + 2], buffer_count_at[both_sent + 3]));
    check(first_read_at[RAM + 32'd12] == both_sent + 4 && commit_at[4] == both_sent + 5,
        $sformatf("pair: stores sent %0d, partly covered load read %0d, committed %0d", both_sent,
        first_read_at[RAM + 32'd12], commit_at[4]));
    finish_case();
end
