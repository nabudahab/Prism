// Run both record kinds at one to eight cycles per beat. From the first read beat to
// the last, the port must have a request in every cycle, so memory alone sets the
// cycles per record: 15 beats for boxes and 7 for a triangle.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb

        reset_case("throughput");
        write_random_ray(1000.0);
        for (int triangle = 0; triangle < 2; triangle++) begin
            for (int waits = 0; waits < 8; waits = 2 * waits + 1) begin
                trial = $sformatf("throughput triangle=%0d waits=%0d", triangle, waits);
                wait_cycles = waits;
                fill(32'h8000_0100, 32, triangle[0], 5);
                start(32'h8000_0100, 32'h8000_1000, 32, triangle[0]);
                await_stop(2, 32, 0);
                check(idle_cycles == 0, $sformatf("the port idles for %0d cycles", idle_cycles));
                if (triangle == 1) begin
                    check_triangles(32'h8000_0100, 32'h8000_1000, 32);
                end
                else begin
                    check_boxes(32'h8000_0100, 32'h8000_1000, 32);
                end
            end
        end
