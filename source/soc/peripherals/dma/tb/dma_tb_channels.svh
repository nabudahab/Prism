// Two DMA channels alternate transfers against the memory model. Check that one channel
// waiting on a request, or receiving a STOP write on every cycle, allows the other to progress.
// Run: make sim source/soc/peripherals/dma/component.toml BENCH=dma_tb

                    trial = "round robin units";
                    configure(0, 256, 2048, 4, 1, 1, 1, 1);
                    configure(1, 512, 2560, 4, 2, 1, 1, 31);
                    start_channel(0);
                    start_channel(1);
                    requests = 32'h8000_0002;
                    wait (history.size() == 16);
                    for (int unit_index = 0; unit_index < 8; unit_index++) begin
                        check(history[2*unit_index].address ==
                            ((unit_index % 2 == 0 ? 512 + (unit_index / 2) * 4 : 256 + (unit_index / 2) * 2) & ~7),
                            "channels alternate complete units");
                    end
                    await_stop(0);
                    await_stop(1);
                    trial = "waiting channel leaves other channel runnable";
                    requests = 0;
                    configure(0, 256, 2048, 2, 0, 1, 1, 1);
                    configure(1, 512, 2560, 2, 0);
                    start_channel(0);
                    start_channel(1);
                    await_stop(1);
                    expect_word(8, 2);
                    requests[1] = 1;
                    await_stop(0);
                    // An accepted STOP suppresses only its own channel's launch.
                    trial = "held STOP to one channel leaves other channel runnable";
                    requests = 0;
                    wait_cycles = 0;
                    configure(0, 256, 2048, 4, 2, 1, 1, 1);
                    start_channel(0);
                    before_beats = history.size();
                    @(negedge clk);
                    cases[case_id].bus.valid = 1;
                    cases[case_id].bus.write = 1;
                    cases[case_id].bus.address = 32'h28;
                    cases[case_id].bus.byte_enable = 8'hf0;
                    cases[case_id].bus.write_data = 0;
                    requests[1] = 1;
                    repeat (30) begin
                        @(negedge clk);
                        check(cases[case_id].bus.ready && !cases[case_id].bus.error, "STOP to channel 1 completes");
                    end
                    check(history.size() == before_beats + 8, "STOP to channel 1 starves channel 0");
                    cases[case_id].bus.valid = 0;
                    requests = 0;
                    await_stop(0);
