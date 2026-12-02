// The DMA register host and memory model check asynchronous reset during a stalled read
// and a stalled write.
// Run: make sim source/soc/peripherals/dma/component.toml BENCH=dma_tb

                    trial = "reset discards stalled read and write";
                    for (int writing = 0; writing < 2; writing++) begin
                        configure(0, 256, 2048, 2, 3);
                        wait_cycles = 20;
                        start_channel(0);
                        wait (cases[case_id].memory.valid && cases[case_id].memory.write == 1'(writing));
                        @(negedge clk);
                        reset_case();
                        for (int channel = 0; channel < 2; channel++) begin
                            for (int offset = 0; offset <= 16; offset += 4) begin
                                expect_word(channel * 32 + offset, 0);
                            end
                        end
                        expect_word(64, 0);
                        expect_word(68, 0);
                        check(!cases[case_id].memory.valid, "reset transfer resumes");
                    end
                    wait_cycles = 0;
                    configure(0, 256, 2048, 1, 3);
                    start_channel(0);
                    await_stop(0);
