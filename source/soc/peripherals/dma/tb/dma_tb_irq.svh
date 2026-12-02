// Drive channel completions and IRQ_ENABLE writes. Check IRQ masking, pending bits, a
// flag raised on its W1C edge, and a refused start's IRQ while the other channel is busy.
// Run: make sim source/soc/peripherals/dma/component.toml BENCH=dma_tb

                    trial = "pending masks and W1C priority";
                    for (int channel = 0; channel < 2; channel++) begin
                        configure(channel, 256, 2048, 0, 0);
                        start_channel(channel);
                        expect_word(68, 32'((1 << (channel + 1)) - 1));
                        check(!irq_level, "masked status raises irq");
                    end
                    write_word(64, 1);
                    check(irq_level, "enabled pending IRQ is a level");
                    repeat (4) begin
                        @(negedge clk);
                        check(irq_level, "pending IRQ loses level");
                    end
                    write_word(16, 2, 4'h2);
                    expect_word(16, 2);
                    write_word(16, 2);
                    check(!irq_level, "masked channel pending leaks to irq");
                    expect_word(68, 2);
                    write_word(64, 2);
                    check(irq_level, "second channel mask");
                    write_word(48, 2);
                    expect_word(68, 0);
                    check(!irq_level, "W1C leaves irq asserted");
                    configure(0, 256, 2048, 1, 0);
                    wait_cycles = 8;
                    start_channel(0);
                    acknowledge_on_beat(1, 2);
                    await_stop(0);
                    expect_word(68, 1);
                    write_word(16, 2);
                    expect_word(68, 0);
                    for (int flag = 2; flag <= 4; flag++) begin
                        configure(0, flag == 4 ? 257 : 256, 2048, 1, 2);
                        fail_beat = flag == 4 ? -1 : history.size() + (flag == 3 ? 1 : 0);
                        write_word(64, 1);
                        start_channel(0);
                        if (flag < 4) begin
                            acknowledge_on_beat(flag == 3, 32'(1 << flag));
                        end
                        if (flag == 4) begin
                            armed[0] = 0;
                        end
                        await_stop(0, 32'(1 << flag));
                        check(irq_level, "error status asserts enabled IRQ");
                        expect_word(68, 1);
                        write_word(16, 32'(1 << flag), 4'h2);
                        expect_word(68, 1);
                        write_word(16, 32'(1 << flag));
                        expect_word(68, 0);
                        check(!irq_level, "error W1C clears IRQ level");
                    end
                    // IRQ_PENDING depends only on the channel's own STATUS flags.
                    trial = "configuration error IRQ beside a busy channel";
                    requests = 0;
                    configure(1, 512, 2560, 2, 2, 1, 1, 1);
                    start_channel(1);
                    write_word(64, 3);
                    configure(0, 258, 2048, 1, 2);
                    start_channel(0);
                    armed[0] = 0;
                    expect_word(16, 16);
                    expect_word(48, 1);
                    expect_word(68, 1);
                    repeat (8) begin
                        @(negedge clk);
                        check(irq_level, "configuration error IRQ while the other channel is busy");
                    end
                    write_word(16, 16);
                    check(!irq_level, "configuration error W1C leaves irq asserted");
                    requests[1] = 1;
                    await_stop(1);
                    requests = 0;
                    check(irq_level, "completion IRQ of the formerly busy channel");
                    expect_word(68, 2);
                    write_word(48, 2);
                    check(!irq_level, "DONE W1C leaves irq asserted");
