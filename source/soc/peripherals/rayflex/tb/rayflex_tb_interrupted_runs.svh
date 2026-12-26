// Combine random waits, a stop at a random time, a failed read and a failed write.
// Whatever ends the run, SOURCE, DESTINATION and COUNT name the first unfinished
// record, every earlier result is correct and nothing after that record's result
// changes. Continuing from those registers then finishes the run.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb

        reset_case("interrupted_runs");
        for (int number = 0; number < 400; number++) begin : interrupted_run
            int records;
            int finished;
            int failed_read; // record whose read fails, or records for none
            int failed_write; // record whose write fails, or records for none
            int polls;
            bit triangle;
            bit stopping;
            logic [31:0] untouched[256];
            trial = $sformatf("interrupted_runs %0d", number);
            triangle = 1'(random_range(0, 1));
            records = random_range(1, 12);
            stopping = random_range(0, 1) == 1;
            read_beats = triangle ? 5 : 12;
            write_beats = triangle ? 2 : 3;
            fail_read = random_range(0, 1) == 1 ? random_range(0, records * read_beats - 1) : -1;
            fail_write = random_range(0, 1) == 1 ? random_range(0, records * write_beats - 1) : -1;
            failed_read = fail_read < 0 ? records : fail_read / read_beats;
            failed_write = fail_write < 0 ? records : fail_write / write_beats;
            random_waits = random_range(0, 2) != 0;
            wait_cycles = 0;
            write_random_ray(1000.0);
            fill(32'h8000_0100, records, triangle, 5);
            for (int i = 0; i < 256; i++) begin
                storage[1024 + i] = random_word();
                untouched[i] = storage[1024 + i];
            end
            start(32'h8000_0100, 32'h8000_1000, records, triangle);
            if (stopping) begin
                repeat (random_range(0, records * 20)) begin
                    @(negedge clk);
                end
                write_word(CONTROL, {30'b0, triangle, 1'b0});
            end
            polls = 0;
            do begin
                read_word(STATUS, value);
                polls++;
                check(polls < 5000, "engine stop timeout");
                check(!value[0] || value[4:1] == 0, "a flag sets before BUSY clears");
            end while (value[0]);

            read_word(COUNT, merged);
            finished = records - int'(merged);
            case (value)
                32'h0: begin
                    check(stopping && finished < records && finished <= failed_read && finished <= failed_write,
                        "a run ends without a flag");
                    check(finished == begun_at_stop, $sformatf("a stop finishes %0d records, %0d had begun", finished, begun_at_stop));
                    check(reads == finished * read_beats && writes == finished * write_beats, "a stop leaves a record half done");
                end

                32'h2: begin
                    check(finished == records && failed_read == records && failed_write == records, "DONE with records left");
                    check(!stopping || begun_at_stop == records, "a stop lets a later record begin");
                end

                32'h4: begin
                    check(finished == failed_read && failed_read <= failed_write && failed_read < records, "READ_ERROR record");
                end

                32'h8: begin
                    check(finished == failed_write && failed_write < failed_read && failed_write < records, "WRITE_ERROR record");
                end

                default: begin
                    check(0, $sformatf("STATUS %h", value));
                end
            endcase
            expect_word(SOURCE, 32'h8000_0100 + 32'(8 * read_beats * finished));
            expect_word(DESTINATION, 32'h8000_1000 + 32'(8 * write_beats * finished));
            for (int i = 2 * write_beats * (finished + (value == 32'h8 ? 1 : 0)); i < 256; i++) begin
                check(storage[1024 + i] == untouched[i], $sformatf("result word %0d changes without its record", i));
            end
            outcomes[value[3:1]]++;

            // Rebase the device's beat counts at the record that the registers name.
            fail_read = -1;
            fail_write = -1;
            run_source = 32'h8000_0100 + 32'(8 * read_beats * finished);
            run_destination = 32'h8000_1000 + 32'(8 * write_beats * finished);
            run_count = records - finished;
            reads = 0;
            writes = 0;
            if (finished < records) begin
                write_word(CONTROL, {30'b0, triangle, 1'b1});
                await_stop(2, records - finished, 0);
            end
            if (triangle) begin
                check_triangles(32'h8000_0100, 32'h8000_1000, records);
            end
            else begin
                check_boxes(32'h8000_0100, 32'h8000_1000, records);
            end
        end
        check(outcomes[0] > 20 && outcomes[1] > 20 && outcomes[2] > 20 && outcomes[4] > 20, "every ending occurs");
        $display("interrupted runs: %0d stopped, %0d done, %0d read errors, %0d write errors",
            outcomes[0], outcomes[1], outcomes[2], outcomes[4]);
