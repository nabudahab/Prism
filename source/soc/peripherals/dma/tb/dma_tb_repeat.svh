// Run REPEAT passes unpaced and paced by request 1 from a fixed source into a
// three-unit ring. Check the reload of SOURCE, DESTINATION and COUNT, DONE and the
// IRQ at each pass end, COUNT zero, that a busy CONTROL write keeps REPEAT, and that
// an error stops a repeating channel with the failed unit current.
// Run: make sim source/soc/peripherals/dma/component.toml BENCH=dma_tb

                    trial = "unpaced repeat reloads each pass";
                    wait_cycles = 1;
                    configure(0, 256, 2048, 3, 2, 1, 1, 0, 1);
                    start_channel(0);
                    expect_word(12, 32'h3d); // ENABLE, SIZE 2, both increments, REPEAT
                    wait (passes[0] >= 3);
                    expect_word(16, 3); // BUSY with DONE from a finished pass
                    write_word(12, 0);
                    armed[0] = 0;
                    stopped[0] = 1;
                    await_stop(0, 2);
                    check(units[0] >= 9, "three passes move nine units");

                    trial = "paced ring receive";
                    requests = 0;
                    units[0] = 0;
                    configure(0, 512, 2048, 3, 0, 0, 1, 1, 1);
                    write_word(64, 1);
                    start_channel(0);
                    for (int unit_index = 0; unit_index < 7; unit_index++) begin
                        // Each unit reads the next byte the modelled peripheral holds.
                        storage[512] = 8'('h40 + unit_index);
                        reference_memory[512] = storage[512];
                        requests[1] = 1;
                        wait (cases[case_id].memory.valid && !cases[case_id].memory.write);
                        @(negedge clk);
                        requests[1] = 0;
                        wait (units[0] == unit_index + 1);
                        @(negedge clk);
                        check(irq_level == (unit_index == 2 || unit_index == 5), "IRQ at each pass end only");
                        if (unit_index == 2 || unit_index == 5) begin
                            expect_word(16, 3);
                            write_word(16, 2);
                            pass_done[0] = 0;
                            check(!irq_level, "DONE W1C clears the pass IRQ");
                        end
                    end
                    expect_word(4, 32'd2049);
                    expect_word(8, 32'd2);
                    write_word(12, 0);
                    armed[0] = 0;
                    stopped[0] = 1;
                    await_stop(0, 0);
                    check(storage[2048] == 8'h46 && storage[2049] == 8'h44 && storage[2050] == 8'h45,
                        "ring holds the latest three units");
                    write_word(64, 0);

                    trial = "repeat with COUNT zero and busy protection";
                    configure(1, 256, 2048, 0, 0, 1, 1, 0, 1);
                    start_channel(1);
                    await_stop(1, 2);
                    expect_word(44, 32'h38);
                    configure(1, 256, 2048, 2, 2, 1, 1, 1, 0);
                    start_channel(1);
                    write_word(44, 32'h0000_0121);
                    expect_word(44, 32'h011d);
                    write_word(44, 0);
                    armed[1] = 0;
                    stopped[1] = 1;
                    await_stop(1, 0);

                    trial = "error ends a repeating channel";
                    configure(0, 256, 2048, 2, 2, 1, 1, 0, 1);
                    before_beats = history.size();
                    fail_beat = before_beats + 5; // write of the second pass's first unit
                    start_channel(0);
                    await_stop(0, 32'h0a); // DONE from the first pass and WRITE_ERROR
                    check(passes[0] == 1 && remaining[0] == 2, "failed unit is the second pass's first");
                    fail_beat = -1;
