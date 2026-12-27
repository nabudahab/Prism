// Cross-check hit identities against the full-result path, including sorted
// box entries and the unused high bits of each ray's final mask beat.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb

        begin : batch_cases
            localparam int RAY_COUNT = 8;
            localparam int DATAPATH_LATENCY = 12; // UnifiedDatapath stages from issue to result
            logic [1023:0] expected[RAY_COUNT]; // 256 records of four boxes
            int records;
            int full_cycles;
            int from;
            int to;
            int stride;
            int completed;
            logic [31:0] flags;
            bit coincided;
            bit cleared;

            reset_case("batch configuration");
            batch_start(0, 0, 0);
            await_stop(2, 0, 0);
            batch_start(0, 0, 1);
            await_stop(16, 0, 1);
            batch_start(0, 257, 1);
            await_stop(16, 0, 1);
            write_word(GEOMETRY, SCENE + 4);
            write_word(RECORDS, 1);
            write_word(CONTROL, 5);
            await_stop(16, 0, 1);
            check(reads == 0 && writes == 0, "an invalid batch reached memory");

            for (int triangle = 0; triangle < 2; triangle++) begin
                reset_case("batch reference");
                write_random_ray(1000.0);
                fill(SCENE, 256, triangle[0], 5);
                full_cycles = 0;
                for (int r = 0; r < RAY_COUNT; r++) begin
                    if (r != 0) begin
                        write_random_ray(1000.0);
                    end
                    for (int w = 0; w < 14; w++) begin
                        read_word(RAY + 4 * w, value);
                        storage[(RAYS % MEMORY_BYTES) / 4 + 14 * r + w] = value;
                    end
                    start(SCENE, FULL, 256, triangle[0]);
                    await_stop(2, 256, 0);
                    check(issues == 256, "full-result issue count");
                    full_cycles += cycles;
                    if (triangle == 1) begin
                        check_triangles(SCENE, FULL, 256);
                    end
                    else begin
                        check_boxes(SCENE, FULL, 256);
                    end
                    expected[r] = '0;
                    for (int i = 0; i < 256; i++) begin
                        from = (FULL % MEMORY_BYTES) / 4;
                        if (triangle == 1) begin
                            expected[r][i] = storage[from + 4 * i + 2][0];
                        end
                        else begin
                            flags = storage[from + 6 * i + 4];
                            for (int j = 0; j < 4; j++) begin
                                expected[r][4 * i + int'(flags[8 + 2 * j +: 2])] = flags[j];
                            end
                        end
                    end
                end
                $display("full triangle=%0d waits=0 tests=%0d busy_clocks=%0d", triangle, 256 * RAY_COUNT, full_cycles);

                wait_cycles = 9;
                full_cycles = 0;
                for (int r = 0; r < RAY_COUNT; r++) begin
                    for (int w = 0; w < 14; w++) begin
                        write_word(RAY + 4 * w, storage[(RAYS % MEMORY_BYTES) / 4 + 14 * r + w]);
                    end
                    start(SCENE, FULL, 256, triangle[0]);
                    await_stop(2, 256, 0);
                    check(issues == 256, "slow full-result issue count");
                    full_cycles += cycles;
                end
                $display("full triangle=%0d waits=9 tests=%0d busy_clocks=%0d", triangle, 256 * RAY_COUNT, full_cycles);

                // 0: a full batch. 1: ten clocks per beat. 2 to 4, 6: record counts at and
                // beside the ends of mask beats. 5: mask writes slower than the tests.
                for (int test = 0; test < 8; test++) begin
                    int beat_clocks;
                    int limit;
                    reset_case($sformatf("batch triangle=%0d test=%0d", triangle, test));
                    records = 256;
                    case (test)
                        1: begin
                            wait_cycles = 9;
                        end

                        2: begin
                            records = 1;
                        end

                        3: begin
                            records = 64;
                        end

                        4: begin
                            records = 65;
                            random_waits = 1;
                        end

                        5: begin
                            records = 255;
                            write_waits = 59;
                        end

                        6: begin
                            records = 17;
                        end

                        // Seven reads and one write use all eight issue clocks.
                        7: begin
                            records = 8;
                        end

                        default: begin
                        end
                    endcase
                    batch_start(triangle[0], records, RAY_COUNT);
                    await_stop(2, RAY_COUNT, 0);
                    check(issues == records * RAY_COUNT, "batch issue count");
                    check(reads == scene_beats + 7 * RAY_COUNT && writes == write_beats * RAY_COUNT, "batch traffic");
                    // When a ray's transfers fit under its tests, allow only
                    // the scene and first ray reads, one synchronous fetch,
                    // consecutive issues, datapath drain and final mask write.
                    beat_clocks = wait_cycles + 1;
                    if (!random_waits && write_waits == 0 && (read_beats + write_beats) * beat_clocks <= records) begin
                        check(last_issue - first_issue + 1 == issues, "gap between batch issues");
                        limit = (scene_beats + read_beats + 1) * beat_clocks + 1 + issues + DATAPATH_LATENCY;
                        check(cycles <= limit, $sformatf("batch took %0d clocks, limit %0d", cycles, limit));
                        $display("batch triangle=%0d waits=%0d tests=%0d busy_clocks=%0d issue_clocks=%0d",
                            triangle, wait_cycles, issues, cycles, last_issue - first_issue + 1);
                    end
                    stride = write_beats * 2;
                    for (int r = 0; r < RAY_COUNT; r++) begin
                        to = (MASKS % MEMORY_BYTES) / 4 + stride * r;
                        for (int b = 0; b < 32 * stride; b++) begin
                            check(storage[to + b / 32][b % 32] == (b < records * (triangle == 1 ? 1 : 4) && expected[r][b]),
                                $sformatf("mask ray=%0d bit=%0d", r, b));
                        end
                    end
                end

                // Sweep the transition from loading geometry to reading
                // rays. Include the held first beat, the issue of a prefetched
                // ray and a mask write with another ray still to read.
                for (int delay = 0; delay < 100; delay++) begin
                    reset_case($sformatf("batch stop triangle=%0d delay=%0d", triangle, delay));
                    wait_cycles = 2;
                    batch_start(triangle[0], 17, RAY_COUNT);
                    wait (reads == scene_beats - 1);
                    repeat (delay) begin
                        @(negedge clk);
                    end
                    write_word(CONTROL, 0);
                    completed = begun_at_stop;
                    await_stop(0, completed, RAY_COUNT - completed);
                    check(reads == scene_beats + 7 * completed && writes == write_beats * completed,
                        "a stop dropped or started a ray");
                end

                for (int fault = 0; fault < 6; fault++) begin
                    reset_case($sformatf("batch interruption triangle=%0d fault=%0d", triangle, fault));
                    wait_cycles = 2;
                    write_word(IRQ_ENABLE, 1);
                    batch_start(triangle[0], 256, RAY_COUNT);
                    completed = 1;
                    case (fault)
                        0: begin
                            fail_read = scene_beats - 1;
                            completed = 0;
                        end

                        1: begin
                            fail_read = scene_beats + 13;
                        end

                        2: begin
                            fail_write = 2 * write_beats - 1;
                        end

                        3: begin
                            fail_read = scene_beats + 7;
                            fail_write = 0;
                            completed = 0;
                        end

                        4: begin
                            write_word(CONTROL, 0);
                            completed = 0;
                        end

                        default: begin
                            wait (reads == scene_beats + 8);
                            write_word(RECORDS, 1);
                            write_word(GEOMETRY, 0);
                            write_word(CONTROL, 0);
                            completed = 2;
                        end
                    endcase
                    await_stop(fault < 2 ? 4 : (fault < 4 ? 8 : 0), completed, RAY_COUNT - completed);
                    expect_word(RECORDS, 256);
                    expect_word(GEOMETRY, SCENE);
                    check(irq == (fault < 4), "batch interrupt");
                    check(writes == (fail_write < 0 ? completed * write_beats : fail_write + 1), "writes after interruption");
                    check(fault != 4 || reads == 1, "a stopped geometry load read past its outstanding beat");
                    fail_read = -1;
                    fail_write = -1;
                    batch_start(triangle[0], 256, RAY_COUNT, completed, 1);
                    await_stop(2, RAY_COUNT - completed, 0);
                    for (int r = 0; r < RAY_COUNT; r++) begin
                        for (int w = 0; w < 2 * write_beats; w++) begin
                            to = (MASKS % MEMORY_BYTES) / 4 + 2 * write_beats * r + w;
                            check(storage[to] == expected[r][32 * w +: 32], "resumed mask");
                        end
                    end
                end

                // Sweep a STATUS write across the edge that ends a failed batch.
                // The flag that sets on that edge survives; a later write clears it.
                coincided = 0;
                cleared = 0;
                for (int delay = 0; delay < 16; delay++) begin
                    bit ended;
                    reset_case($sformatf("batch flag clear triangle=%0d delay=%0d", triangle, delay));
                    wait_cycles = 2;
                    fail_read = 1;
                    batch_start(triangle[0], 1, 1);
                    repeat (delay) begin
                        @(negedge clk);
                    end
                    ended = !dut.busy;
                    coincided |= dut.drained;
                    cleared |= ended;
                    raw_access(1, 0, 8'hf0, {32'h1e, 32'b0}, result, 0, 1);
                    do begin
                        read_word(STATUS, value);
                    end while (value[0]);
                    check(value == (ended ? 0 : 4), $sformatf("STATUS after a clear got=%h", value));
                end
                check(coincided && cleared, "the STATUS writes missed the end of the batch");
                fail_read = -1;

                batch_start(triangle[0], 256, RAY_COUNT);
                wait (memory.valid && memory.write);
                reset_case("reset during batch write");
                expect_word(GEOMETRY, 0);
                expect_word(RECORDS, 0);
                expect_word(STATUS, 0);
            end
        end
