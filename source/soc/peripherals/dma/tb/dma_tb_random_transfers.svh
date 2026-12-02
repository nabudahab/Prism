// The DMA register host and memory model check 200 seeded copies with random
// zero-to-five-cycle waits.
// Run: make sim source/soc/peripherals/dma/component.toml BENCH=dma_tb

                    trial = "xorshift seed 38a57c98 random copies and waits";
                    random_waits = 1;
                    for (int iteration = 0; iteration < 200; iteration++) begin
                        size = int'(random_word() % 4);
                        source_offset = int'(random_word() % (8 >> size)) << size;
                        destination_offset = int'(random_word() % (8 >> size)) << size;
                        count = 1 + int'(random_word() % 12);
                        source_inc = 1'(random_word());
                        destination_inc = 1'(random_word());
                        configure(iteration % 2, 256 + source_offset, 2048 + destination_offset, count, size, source_inc, destination_inc);
                        before_beats = history.size();
                        start_channel(iteration % 2);
                        await_stop(iteration % 2);
                        check(history.size() == before_beats + 2 * count, "random beat count");
                    end
