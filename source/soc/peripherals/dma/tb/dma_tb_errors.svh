// Inject read and write errors at the memory target. Check that only the failing DMA
// channel stops and retains the failed unit's registers.
// Run: make sim source/soc/peripherals/dma/component.toml BENCH=dma_tb

                    trial = "read and write errors isolate channels";
                    for (int writing = 0; writing < 2; writing++) begin
                        for (int channel = 0; channel < 2; channel++) begin
                            requests = 0;
                            configure(1 - channel, 256 + (1 - channel) * 256, 2048 + (1 - channel) * 512, 2, 2, 1, 1, 1);
                            start_channel(1 - channel);
                            configure(channel, 256 + channel * 256, 2048 + channel * 512, 3, 2);
                            before_beats = history.size();
                            fail_beat = before_beats + 2 + writing;
                            wait_cycles = 4;
                            start_channel(channel);
                            wait (history.size() >= before_beats + 2 && cases[case_id].memory.valid && !cases[case_id].memory.write);
                            @(negedge clk);
                            requests[1] = 1;
                            await_stop(channel, writing == 0 ? 4 : 8);
                            check(remaining[channel] == 2, "failed unit remains current");
                            await_stop(1 - channel);
                            fail_beat = -1;
                            start_channel(channel);
                            await_stop(channel);
                            write_word(channel * 32 + 16, 2);
                        end
                    end
