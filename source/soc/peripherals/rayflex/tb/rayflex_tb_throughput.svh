// Check the first read after START and continuous port use through the last read
// at one to eight cycles per beat. Stall the first write to queue a second result,
// then check for consecutive writes after the last read. Slow writes must
// also leave enough read bandwidth to overlap the final triangle test.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb

        reset_case("throughput");
        write_random_ray(1000.0);
        for (int triangle = 0; triangle < 2; triangle++) begin
            for (int waits = 0; waits < 8; waits = 2 * waits + 1) begin
                trial = $sformatf("throughput triangle=%0d waits=%0d", triangle, waits);
                wait_cycles = waits;
                fill(32'h8000_0100, 32, triangle[0], 5);
                start(32'h8000_0100, 32'h8000_1000, 32, triangle[0]);
                check(memory.valid && !memory.write, "no read in the cycle after START");
                await_stop(2, 32, 0);
                check(idle_cycles == 0, $sformatf("the port idles for %0d cycles", idle_cycles));
                if (triangle == 1) begin
                    check_triangles(32'h8000_0100, 32'h8000_1000, 32);
                end
                else begin
                    check_boxes(32'h8000_0100, 32'h8000_1000, 32);
                end
            end

            trial = $sformatf("queued results triangle=%0d", triangle);
            wait_cycles = 0;
            fill(32'h8000_0100, 2, triangle[0], 5);
            start(32'h8000_0100, 32'h8000_1000, 2, triangle[0]);
            wait (memory.valid && memory.write);
            // Both records fit before the first write. Hold it longer than
            // the datapath latency so the second result is waiting.
            wait_cycles = 20;
            wait (writes == 1);
            wait_cycles = 0;
            repeat (2 * write_beats - 1) begin
                @(posedge clk);
                check(memory.valid && memory.write && memory.ready, "gap between queued writes");
            end
            await_stop(2, 2, 0);
            if (triangle == 1) begin
                check_triangles(32'h8000_0100, 32'h8000_1000, 2);
            end
            else begin
                check_boxes(32'h8000_0100, 32'h8000_1000, 2);
            end
        end

        // Four triangles take 20 single-cycle reads and 8 eight-cycle writes.
        // The earlier writes can cover the last test if its reads make progress.
        trial = "triangles with slow writes";
        write_waits = 7;
        fill(32'h8000_0100, 4, 1, 5);
        start(32'h8000_0100, 32'h8000_1000, 4, 1);
        while (writes < run_count * write_beats) begin
            check(memory.valid, "idle port with slow writes");
            @(negedge clk);
        end
        await_stop(2, 4, 0);
        check_triangles(32'h8000_0100, 32'h8000_1000, 4);
