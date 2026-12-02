// Drive request lines 1 and 31 and issue STOP as a request rises. Check unit pacing,
// priority of the accepted stop, and that COUNT 65536 arms a paced channel.
// Run: make sim source/soc/peripherals/dma/component.toml BENCH=dma_tb

                    trial = "request sampled between units";
                    wait_cycles = 4;
                    for (int request_number = 1; request_number <= 31; request_number += 30) begin
                        configure(0, 256, 2048, 3, 0, 1, 1, request_number);
                        start_channel(0);
                        before_beats = history.size();
                        repeat (8) begin
                            @(negedge clk);
                            check(!cases[case_id].memory.valid, "beat while request low");
                        end
                        for (int unit_index = 0; unit_index < 3; unit_index++) begin
                            requests[request_number] = 1;
                            wait (cases[case_id].memory.valid && !cases[case_id].memory.write);
                            @(negedge clk);
                            requests[request_number] = 0;
                            wait (history.size() == before_beats + 2 * (unit_index + 1));
                            repeat (8) begin
                                @(negedge clk);
                                check(!cases[case_id].memory.valid, "served request repeats a unit");
                            end
                            expect_word(8, 32'(2 - unit_index));
                            expect_word(16, unit_index == 2 ? 2 : 1);
                        end
                        await_stop(0);
                    end
                    trial = "idle stop wins over request becoming ready";
                    for (int channel = 0; channel < 2; channel++) begin
                        requests = 0;
                        configure(channel, 256 + channel * 256, 2048 + channel * 512, 2, 2, 1, 1, 1);
                        start_channel(channel);
                        before_beats = history.size();
                        @(negedge clk);
                        requests[1] = 1;
                        cases[case_id].bus.valid = 1;
                        cases[case_id].bus.write = 1;
                        cases[case_id].bus.address = 32'(channel * 32 + 8);
                        cases[case_id].bus.byte_enable = 8'hf0;
                        cases[case_id].bus.write_data = 0;
                        @(posedge clk);
                        #2;
                        check(!cases[case_id].memory.valid && !cases[case_id].dut.busy[channel],
                            "accepted idle stop launches a unit");
                        @(negedge clk);
                        cases[case_id].bus.valid = 0;
                        requests = 0;
                        armed[channel] = 0;
                        stopped[channel] = 1;
                        repeat (6) begin
                            @(negedge clk);
                            check(!cases[case_id].memory.valid, "stopped idle channel issues a beat");
                        end
                        await_stop(channel, 0);
                        check(history.size() == before_beats && remaining[channel] == 2,
                            "idle stop changes memory or COUNT");
                    end
                    // COUNT is a 32-bit unit count; 65536 has zero low half but is positive.
                    trial = "paced channel arms with COUNT 65536";
                    requests = 0;
                    wait_cycles = 0;
                    configure(0, 256, 2048, 65536, 0, 1, 1, 1);
                    start_channel(0);
                    before_beats = history.size();
                    expect_word(16, 1);
                    repeat (4) begin
                        @(negedge clk);
                        check(!cases[case_id].memory.valid, "beat while request low");
                    end
                    requests[1] = 1;
                    wait (cases[case_id].memory.valid && !cases[case_id].memory.write);
                    @(negedge clk);
                    requests[1] = 0;
                    wait (history.size() == before_beats + 2);
                    expect_word(8, 32'd65535);
                    expect_word(16, 1);
                    write_word(12, 0);
                    stopped[0] = 1;
                    armed[0] = 0;
                    await_stop(0, 0);
