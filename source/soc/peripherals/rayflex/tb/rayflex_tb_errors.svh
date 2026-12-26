// Fail the first and last beat of a second record's read and write. Each failure
// stops the engine with the registers naming that record, and a restart finishes it.
// An earlier record's write failure takes precedence over a later read failure.
// A failed final write must discard a waiting result.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb

        reset_case("errors");
        write_random_ray(1000.0);
        for (int triangle = 0; triangle < 2; triangle++) begin
            trial = $sformatf("queued result after write failure triangle=%0d", triangle);
            fill(32'h8000_0100, 2, triangle[0], 5);
            start(32'h8000_0100, 32'h8000_1000, 2, triangle[0]);
            fail_write = write_beats - 1;
            wait (memory.valid && memory.write);
            wait_cycles = 20; // let the second result reach the output before the failure
            await_stop(8, 0, 2);
            check(writes == write_beats, "a queued result follows a failed final write");
            wait_cycles = 0;
            fail_write = -1;

            for (int place = 0; place < 4; place++) begin
                trial = $sformatf("errors triangle=%0d place=%0d", triangle, place);
                fill(32'h8000_0100, 3, triangle[0], 5);
                read_beats = triangle == 1 ? 5 : 12;
                write_beats = triangle == 1 ? 2 : 3;
                case (place)
                    0: begin
                        fail_read = read_beats;
                    end

                    1: begin
                        fail_read = 2 * read_beats - 1;
                    end

                    2: begin
                        fail_write = write_beats;
                    end

                    default: begin
                        fail_write = 2 * write_beats - 1;
                        fail_read = 2 * read_beats;
                    end
                endcase
                start(32'h8000_0100, 32'h8000_1000, 3, triangle[0]);
                await_stop(place < 2 ? 4 : 8, 1, 2);
                check(writes == (place < 2 ? write_beats : fail_write + 1), "results before the failed record are written");
                fail_read = -1;
                fail_write = -1;
                start(32'h8000_0100, 32'h8000_1000, 3, triangle[0]);
                await_stop(2, 3, 0);
                if (triangle == 1) begin
                    check_triangles(32'h8000_0100, 32'h8000_1000, 3);
                end
                else begin
                    check_boxes(32'h8000_0100, 32'h8000_1000, 3);
                end
            end
        end
