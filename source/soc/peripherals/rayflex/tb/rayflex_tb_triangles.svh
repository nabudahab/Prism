// Run random triangles and compare each with the watertight test. Random winding
// presents front and back faces. Trials 20 and up add waits.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb

        reset_case("triangles");
        hits = 0;
        misses = 0;
        for (int number = 0; number < 40; number++) begin
            trial = $sformatf("triangles %0d", number);
            random_waits = number >= 20;
            write_random_ray(1000.0);
            fill(32'h8000_0100, 32, 1, 5);
            start(32'h8000_0100, 32'h8000_1000, 32, 1);
            await_stop(2, 32, 0);
            check(reads == 32 * 5 && writes == 32 * 2, "triangle run beat count");
            check_triangles(32'h8000_0100, 32'h8000_1000, 32);
        end
        check(hits > 100 && misses > 50, "triangle stimulus reaches both outcomes");
        $display("triangles: %0d hits, %0d misses", hits, misses);
