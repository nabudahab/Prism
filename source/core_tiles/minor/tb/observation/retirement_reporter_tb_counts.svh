// counts case of retirement_reporter_tb: cycles with no, one and LANES
// records, then 200 cycles with a seeded pseudo-random number of them.
// Included by retirement_reporter_tb_fixture (retirement_reporter_tb.sv) with
// CASE="counts".
// Run: make sim source/core_tiles/minor/core.toml BENCH=retirement_reporter_tb
initial begin : run_case
    int count;
    int unsigned seed;

    start_case();

    // 0, 1 and LANES commits per cycle; nothing repeats.
    publish();
    expect_clear_from(0);
    commits[0] = instruction_at(32'h100);
    publish();
    expect_lane(0, 32'h100);
    expect_clear_from(1);
    for (int lane = 0; lane < LANES; lane++) begin
        commits[lane] = instruction_at(32'h104 + 32'(4 * lane));
    end
    publish();
    for (int lane = 0; lane < LANES; lane++) begin
        expect_lane(lane, 32'h104 + 32'(4 * lane));
    end
    expect_clear_from(LANES);
    publish();
    expect_clear_from(0);

    // Seeded random commit counts: lanes and numbers stay contiguous.
    seed = 32'd17;
    repeat (200) begin
        seed = seed * 32'd1103515245 + 32'd12345;
        count = int'((seed >> 16) % (LANES + 1));
        for (int lane = 0; lane < count; lane++) begin
            commits[lane] = instruction_at(32'h1000 + 32'(lane * 4));
        end
        publish();
        for (int lane = 0; lane < count; lane++) begin
            expect_lane(lane, 32'h1000 + 32'(lane * 4));
        end
        expect_clear_from(count);
    end

    finish_case();
end
