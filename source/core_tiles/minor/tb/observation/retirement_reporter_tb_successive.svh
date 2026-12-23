// successive case of retirement_reporter_tb: a store, an interrupt and a halt
// record on lane 0 in successive cycles, then a record the halt suppresses.
// Included by retirement_reporter_tb_fixture (retirement_reporter_tb.sv) with
// CASE="successive".
// Run: make sim source/core_tiles/minor/core.toml BENCH=retirement_reporter_tb
initial begin : run_case
    start_case();

    // One record per cycle on lane 0, without an idle cycle between them.
    commits[0] = store_at(32'h804);
    publish();
    check_store(report.retired[0], 32'h804);
    expect_lane(0, 32'h804);
    expect_clear_from(1);
    commits[0] = interrupt_at(32'h809);
    publish();
    check_interrupt(report.retired[0]);
    expect_lane(0, aligned_pc(32'h809));
    expect_clear_from(1);
    commits[0] = halt_at(32'h80C);
    publish();
    if (!report.retired[0].halt || report.retired[0].trap || report.retired[0].rd_write) begin
        fail("halt record not normalized");
    end
    expect_lane(0, 32'h80C);
    expect_clear_from(1);
    commits[0] = store_at(32'h810);
    publish();
    expect_clear_from(0);

    finish_case();
end
