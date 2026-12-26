// Reset during a stalled read, during the computation and during a stalled write.
// The following run must return only its own results.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb

        for (int place = 0; place < 3; place++) begin
            reset_case($sformatf("reset_run %0d", place));
            write_random_ray(1000.0);
            fill(32'h8000_0100, 2, 0, 32);
            wait_cycles = 20;
            start(32'h8000_0100, 32'h8000_1000, place == 1 ? 1 : 2, 0);
            case (place)
                0: begin
                    wait (reads == 3);
                end

                1: begin
                    wait (reads == 12);
                    repeat (5) begin
                        @(negedge clk);
                    end
                    check(!memory.valid, "the record is in the datapath");
                end

                default: begin
                    wait (memory.valid && memory.write);
                end
            endcase
            reset_case($sformatf("reset_run %0d", place));
            for (int offset = 0; offset <= AXES; offset += 4) begin
                if (offset <= IRQ_PENDING || offset >= RAY) begin
                    expect_word(offset, 0);
                end
            end
            repeat (30) begin
                @(negedge clk);
                check(!memory.valid, "a reset run resumes");
            end
            write_random_ray(1000.0);
            fill(32'h8000_0100, 2, 0, 32);
            start(32'h8000_0100, 32'h8000_1000, 2, 0);
            await_stop(2, 2, 0);
            check_boxes(32'h8000_0100, 32'h8000_1000, 2);
        end
