// Vary DMA copy width, offsets and increments against a byte-addressed reference. Check
// beats whose addresses set bits 31:12, zero counts, refused starts, stop and restart.
// Run: make sim source/soc/peripherals/dma/component.toml BENCH=dma_tb

                    trial = "all unit sizes source offsets destination offsets increments";
                    for (int size_code = 0; size_code < 4; size_code++) begin
                        for (int source_lane = 0; source_lane < 8; source_lane += (1 << size_code)) begin
                            for (int destination_lane = 0; destination_lane < 8; destination_lane += (1 << size_code)) begin
                                for (int increments = 0; increments < 4; increments++) begin
                                    configure(0, 256 + source_lane, 2048 + destination_lane, 3, size_code,
                                        1'(increments), 1'(increments >> 1));
                                    before_beats = history.size();
                                    start_channel(0);
                                    await_stop(0);
                                    check(history.size() == before_beats + 6, "three units need six beats");
                                end
                            end
                        end
                    end
                    // SOURCE advances by the unit size with a full 32-bit add, so a transfer
                    // runs on across a 4 KiB boundary instead of returning to the page base.
                    trial = "source increment crosses 4 KiB boundary";
                    for (int page = 32'h1000; page <= 32'h2000; page += 32'h1000) begin
                        for (int size_code = 0; size_code < 4; size_code++) begin
                            configure(0, page - 2 * (1 << size_code), 2048, 4, size_code);
                            before_beats = history.size();
                            start_channel(0);
                            await_stop(0);
                            check(history[before_beats + 4].address == 32'(page) &&
                                history[before_beats + 6].address == ((page + (1 << size_code)) & ~7),
                                "SOURCE beat after the 4 KiB boundary");
                        end
                    end
                    // Each direction puts all of bits 31:12 on one side's beats and
                    // bit 31 alone on the other's. The memory aliases both into 4 KiB,
                    // so the model's exact beat-address checks see the high bits.
                    trial = "beat addresses carry bits 31:12";
                    for (int direction = 0; direction < 2; direction++) begin
                        configure(0, direction == 0 ? 32'hffff_f100 : 32'h8000_0100,
                            direction == 0 ? 32'h8000_0800 : 32'hffff_f800, 2, 2);
                        start_channel(0);
                        await_stop(0);
                    end
                    trial = "zero count and refused starts";
                    configure(0, 256, 2048, 0, 3);
                    before_beats = history.size();
                    start_channel(0);
                    await_stop(0);
                    check(history.size() == before_beats, "zero count issues a beat");
                    for (int bad = 0; bad < 3; bad++) begin
                        configure(0, bad == 0 ? 257 : 256, bad == 1 ? 2049 : 2048, 1, 3, 1, 1, bad == 2 ? 2 : 0);
                        start_channel(0);
                        armed[0] = 0;
                        await_stop(0, 16);
                    end
                    // A refused start does not start the channel, so COUNT zero cannot report DONE.
                    configure(0, 257, 2048, 0, 3);
                    before_beats = history.size();
                    start_channel(0);
                    await_stop(0, 16);
                    check(history.size() == before_beats, "refused zero-count start issues a beat");
                    trial = "stop in flight then restart";
                    configure(0, 256, 2048, 3, 2);
                    wait_cycles = 10;
                    start_channel(0);
                    wait (cases[case_id].memory.valid && !cases[case_id].memory.write);
                    write_word(12, 0);
                    stopped[0] = 1;
                    expect_word(16, 1);
                    await_stop(0, 0);
                    check(remaining[0] == 2, "stop completes exactly the in-flight unit");
                    wait_cycles = 1;
                    start_channel(0);
                    await_stop(0);
