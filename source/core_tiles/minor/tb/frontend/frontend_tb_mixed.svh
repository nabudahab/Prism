// frontend_tb case mixed: 16-bit and 32-bit instructions in every alignment,
// including 32-bit instructions that straddle a line, a c.j to a straddling
// target and a six-iteration loop whose straddling head is the target of a
// c.bnez.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb

task automatic case_mixed();
    reset_case("mixed", 1'b1);
    load_mixed();
    run_case();
    expect_outcomes(32'h022, 1, 0, 0, 0);
    expect_outcomes(32'h044, 2, 3, 1, 0);
    expect_register(13, 32'd7);
    expect_register(15, 32'd7);
    expect_register(9, 32'd8);
endtask
