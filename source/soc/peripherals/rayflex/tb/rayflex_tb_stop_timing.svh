// Stop a run of four records in each cycle of its first three. Only the records whose
// first read is on the port by that edge may finish. The sweep must include a stop as
// a record's last read completes and a stop during a write with the next record unread.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb

        reset_case("stop_timing");
        write_random_ray(1000.0);
        for (int triangle = 0; triangle < 2; triangle++) begin : stop_sweep
            int boundary_stops;
            int reserved_stops;
            int finished;
            boundary_stops = 0;
            reserved_stops = 0;
            for (int setting = 0; setting < 6; setting++) begin
                // Setting 5 slows only each record's last read, so a box result is
                // written before the next record's first read.
                wait_cycles = setting % 5;
                last_read_waits = setting / 5;
                for (int delay = 0; delay < 3 * ((triangle == 1 ? 7 : 15) * (wait_cycles + 1) + last_read_waits); delay++) begin
                    trial = $sformatf("stop_timing triangle=%0d setting=%0d delay=%0d", triangle, setting, delay);
                    fill(32'h8000_0100, 4, triangle[0], 5);
                    start(32'h8000_0100, 32'h8000_1000, 4, triangle[0]);
                    repeat (delay) begin
                        @(negedge clk);
                    end
                    // start returns on a falling edge. Delay zero puts STOP on
                    // the first read, even if that request has to wait.
                    raw_access(1, CONTROL, 8'h0f, {62'b0, triangle[0], 1'b0}, result, 0, 1);
                    boundary_stops += int'(boundary_at_stop);
                    reserved_stops += int'(reserved_at_stop);
                    finished = begun_at_stop;
                    if (delay == 0) begin
                        check(finished == 1, "an immediate stop must finish the first record");
                    end
                    await_stop(finished == 4 ? 2 : 0, finished, 4 - finished);
                    check(reads == finished * read_beats && writes == finished * write_beats, "a stop leaves a record half done");
                    if (triangle == 1) begin
                        check_triangles(32'h8000_0100, 32'h8000_1000, finished);
                    end
                    else begin
                        check_boxes(32'h8000_0100, 32'h8000_1000, finished);
                    end
                end
            end
            $display("stop timing triangle=%0d: %0d at a last read, %0d during a write before a first read",
                triangle, boundary_stops, reserved_stops);
            check(boundary_stops > 0, "no stop meets a last read");
            check(reserved_stops > 0, "no stop meets a write before a first read");
        end
