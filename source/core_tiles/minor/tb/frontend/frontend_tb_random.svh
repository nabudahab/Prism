// frontend_tb case random: the loop, mixed, calls and fault programs, eight
// times each, with random line waits of 0-3 cycles, execute_can_reserve high
// 70% of cycles, hold_fetch high 5% of cycles and 0-3 extra cycles before
// each branch record. Program order, instruction fields and fault records are
// checked; timing and outcome counts depend on the random waits and are not.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb

task automatic case_random();
    for (int round = 0; round < 8; round++) begin
        reset_case($sformatf("random loop %0d", round), 1'b0);
        load_loop();
        run_case();

        reset_case($sformatf("random mixed %0d", round), 1'b0);
        load_mixed();
        run_case();

        reset_case($sformatf("random calls %0d", round), 1'b0);
        load_calls();
        run_case();
        expect_register(6, 32'd18);

        reset_case($sformatf("random fault %0d", round), 1'b0);
        load_fault();
        run_case();
        expect_register(9, 32'd1);
    end
endtask
