// The DMA register host and memory model check reset values, byte merging, byte-0 effects,
// illegal accesses, busy-write protection.
// Run: make sim source/soc/peripherals/dma/component.toml BENCH=dma_tb

                    trial = "reset and register byte merging";
                    for (int channel = 0; channel < 2; channel++) begin
                        for (int offset = 0; offset <= 16; offset += 4) begin
                            expect_word(channel * 32 + offset, 0);
                        end
                        for (int offset = 0; offset <= 8; offset += 4) begin
                            merged = 0;
                            for (int lane = 0; lane < 4; lane++) begin
                                value = 32'hb7a6_9584 ^ (32'(lane) * 32'h1111_1111);
                                write_word(channel * 32 + offset, value, 4'(1 << lane));
                                merged = (merged & ~(32'hff << (8 * lane))) | (value & (32'hff << (8 * lane)));
                                expect_word(channel * 32 + offset, merged);
                            end
                        end
                        write_word(channel * 32 + 12, 32'hffff_fffe);
                        expect_word(channel * 32 + 12, 32'h1f3e);
                        write_word(channel * 32 + 12, 32'h0000_0101, 4'h2);
                        expect_word(channel * 32 + 12, 32'h013e);
                        write_word(channel * 32 + 12, 32'h0000_0018, 4'h1);
                        expect_word(channel * 32 + 12, 32'h0118);
                    end
                    expect_word(64, 0);
                    expect_word(68, 0);
                    write_word(64, 3, 4'h2);
                    expect_word(64, 0);
                    write_word(64, 32'hffff_ffff);
                    expect_word(64, 3);
                    write_word(68, 32'hffff_ffff);
                    expect_word(68, 0);
                    trial = "illegal accesses preserve registers";
                    for (int index = 0; index < 12; index++) begin
                        int offset;
                        offset = index < 10 ? (index / 5) * 32 + (index % 5) * 4 : 64 + (index - 10) * 4;
                        raw_access(0, 32'(offset & ~7), offset[2] ? 8'hf0 : 8'h0f, 0, result);
                        snapshot[index] = offset[2] ? result[63:32] : result[31:0];
                    end
                    for (int offset = 0; offset < 128; offset += 4) begin
                        bit legal;
                        legal = offset inside {0, 4, 8, 12, 16, 32, 36, 40, 44, 48, 64, 68};
                        if (!legal) begin
                            raw_access(1, 32'(offset & ~7), offset[2] ? 8'hf0 : 8'h0f, '1, result, 1);
                            raw_access(0, 32'(offset & ~7), offset[2] ? 8'hf0 : 8'h0f, 0, result, 1);
                        end
                    end
                    raw_access(1, 0, 0, '1, result, 1);
                    raw_access(1, 0, 8'hff, '1, result, 1);
                    raw_access(0, 0, 0, 0, result, 1);
                    raw_access(0, 0, 8'hff, 0, result, 1);
                    for (int offset = 1; offset < 8; offset++) begin
                        raw_access(1, 32'(offset), 8'h0f, '1, result, 1);
                        raw_access(0, 32'(offset), 8'hf0, 0, result, 1);
                    end
                    for (int index = 0; index < 12; index++) begin
                        int offset;
                        offset = index < 10 ? (index / 5) * 32 + (index % 5) * 4 : 64 + (index - 10) * 4;
                        expect_word(offset, snapshot[index]);
                    end
                    expect_word(12, 32'h0118);
                    expect_word(44, 32'h0118);
                    expect_word(64, 3);
                    trial = "busy write protection and stop";
                    configure(0, 256, 2048, 3, 2, 1, 1, 1);
                    start_channel(0);
                    expect_word(16, 1);
                    write_word(0, 0);
                    write_word(4, 0);
                    write_word(8, 0);
                    write_word(12, 32'h1f07);
                    expect_word(0, 256);
                    expect_word(4, 2048);
                    expect_word(8, 3);
                    expect_word(12, 32'h011d);
                    write_word(16, '1);
                    expect_word(16, 1);
                    write_word(12, 32'hffff_fffe, 4'h2);
                    expect_word(12, 32'h011d);
                    write_word(12, 32'hffff_fffe);
                    armed[0] = 0;
                    expect_word(12, 32'h011c);
                    await_stop(0, 0);
