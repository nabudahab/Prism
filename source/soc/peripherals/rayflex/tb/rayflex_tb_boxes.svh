// Run random box records and compare every entry with the slab test. Extents of 6
// and 1000 make the length limit decide some results. Trials 20 and up add waits.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb

        reset_case("boxes");
        hits = 0;
        misses = 0;
        for (int number = 0; number < 40; number++) begin
            trial = $sformatf("boxes %0d", number);
            random_waits = number >= 20;
            write_random_ray(number % 4 == 3 ? 6.0 : 1000.0);
            fill(32'h8000_0100, 8, 0, 32);
            start(32'h8000_0100, 32'h8000_1000, 8, 0);
            await_stop(2, 8, 0);
            check(reads == 8 * 12 && writes == 8 * 3, "box run beat count");
            check_boxes(32'h8000_0100, 32'h8000_1000, 8);
        end
        check(hits > 50 && misses > 50, "box stimulus reaches both outcomes");
        $display("boxes: %0d hits, %0d misses", hits, misses);
