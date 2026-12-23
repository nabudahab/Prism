// Fail the first and last beat of a second record's read and write. Each failure
// stops the engine with the registers naming that record, and a restart finishes it.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb

        reset_case("errors");
        write_random_ray(1000.0);
        for (int triangle = 0; triangle < 2; triangle++) begin
            for (int place = 0; place < 4; place++) begin
                trial = $sformatf("errors triangle=%0d place=%0d", triangle, place);
                fill(32'h8000_0100, 3, triangle[0], 5);
                read_beats = triangle == 1 ? 5 : 12;
                write_beats = triangle == 1 ? 2 : 3;
                fail_beat = read_beats + write_beats;
                case (place)
                    1: begin
                        fail_beat += read_beats - 1;
                    end

                    2: begin
                        fail_beat += read_beats;
                    end

                    3: begin
                        fail_beat += read_beats + write_beats - 1;
                    end

                    default: begin
                    end
                endcase
                start(32'h8000_0100, 32'h8000_1000, 3, triangle[0]);
                await_stop(place < 2 ? 4 : 8, 1, 2);
                check(beats == fail_beat + 1, "no beat follows a failed one");
                fail_beat = -1;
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
