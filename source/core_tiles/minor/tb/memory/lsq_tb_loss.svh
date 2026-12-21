// loss case of lsq_tb: committed stores that the cache completes with
// access_fault.
//   lost store: a committed store that the cache faults is reported once.
//   lost store forwarding: a load of a lost store's bytes, pushed in the
//     cycle the loss is reported, reads the cache and faults.
//   loss reports: cache reports alone, a cache report in the cycle the LSQ
//     would report, and two lost stores on different lines while the cache
//     reports for three cycles; every report reaches writeback_failed.
// Included by lsq_tb_fixture (lsq_tb.sv) with CASE="loss".
// Run: make sim source/core_tiles/minor/core.toml BENCH=lsq_tb
initial begin : run_case
    start_case(20000);
    pending_ops.push_back(make_op(OP_STORE, 40, FAULT_LINE + 32'd4, ACCESS_WORD, 1'b0, 32'h0badf00d, 0, -1));
    run_to_drain();
    repeat (4) @(posedge clk);

    pending_ops.push_back(make_op(OP_STORE, 112, FAULT_LINE + 32'd8, ACCESS_WORD, 1'b0, 32'h1d1e1f20, 0, -1));
    // With one commit per cycle the ALU micro-op leaves a cycle later.
    pending_ops.push_back(make_op(OP_ALU, 113, '0, ACCESS_WORD, 1'b0, '0, COMMITS == 1 ? 2 : 3, -1));
    pending_ops.push_back(make_op(OP_LOAD, 114, FAULT_LINE + 32'd8, ACCESS_WORD, 1'b0, '0, 0, 1));
    run_to_drain();
    check(push_at[114] == report_at, $sformatf("lost store forwarding: load pushed %0d, loss reported %0d",
        push_at[114], report_at));
    pending_ops.push_back(make_op(OP_STORE, 115, FAULT_LINE + 32'd9, ACCESS_BYTE, 1'b0, 32'h21, 0, -1));
    pending_ops.push_back(make_op(OP_ALU, 116, '0, ACCESS_WORD, 1'b0, '0, 1, -1));
    pending_ops.push_back(make_op(OP_LOAD, 117, FAULT_LINE + 32'd8, ACCESS_WORD, 1'b0, '0, 0, -1));
    run_to_drain();

    cache_reports_wanted = 2;
    repeat (4) @(posedge clk);
    check(cache_reports_seen == 2, "loss reports: the cache's reports did not pass through");
    reports_after_fault = 1;
    pending_ops.push_back(make_op(OP_STORE, 120, FAULT_LINE + 32'd0, ACCESS_WORD, 1'b0, 32'h22232425, 0, -1));
    run_to_drain();
    repeat (4) @(posedge clk);
    reports_after_fault = 3;
    pending_ops.push_back(make_op(OP_STORE, 121, FAULT_LINE + 32'd0, ACCESS_WORD, 1'b0, 32'h26272829, 0, -1));
    pending_ops.push_back(make_op(OP_STORE, 122, FAULT_LINE + 32'd16, ACCESS_WORD, 1'b0, 32'h2a2b2c2d, 0, -1));
    run_to_drain();
    repeat (8) @(posedge clk);
    reports_after_fault = 0;
    check(lost_expected.size() == 0 && cache_reports_seen == cache_reports_made,
        "loss reports: a lost store or a cache report was not reported");
    finish_case();
end
