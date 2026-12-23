// halt case of retirement_reporter_tb: a halt record suppresses the younger
// lanes of its cycle and every later record until reset, which restarts order
// numbers at zero.
// Included by retirement_reporter_tb_fixture (retirement_reporter_tb.sv) with
// CASE="halt".
// Run: make sim source/core_tiles/minor/core.toml BENCH=retirement_reporter_tb
initial begin : run_case
    start_case();

    // A halt record ends publication until reset, including the younger
    // lanes of its own cycle.
    commits[0] = halt_at(32'h600);
    for (int lane = 1; lane < LANES; lane++) begin
        commits[lane] = instruction_at(32'h600 + 32'(4 * lane));
    end
    publish();
    if (!report.retired[0].halt || report.retired[0].pc_after !== 32'h604) begin
        fail("halt record");
    end
    expect_lane(0, 32'h600);
    expect_clear_from(1);
    repeat (3) begin
        commits[0] = instruction_at(32'h700);
        publish();
        expect_clear_from(0);
    end

    // Reset restarts numbering at zero.
    n_rst = 1'b0;
    #1;
    expect_clear_from(0);
    n_rst = 1'b1;
    expected_order = 0;
    commits[0] = instruction_at(32'h800);
    publish();
    expect_lane(0, 32'h800);
    expect_clear_from(1);

    finish_case();
end
