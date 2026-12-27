// Check reset values, byte merging, the byte-0 rule and the accesses that complete with error.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb

        reset_case("registers");
        for (int offset = 0; offset < 'h80; offset += 4) begin
            if (offset <= RECORDS || (offset >= RAY && offset <= AXES)) begin
                expect_word(offset, 0);
            end
            else begin
                raw_access(0, 32'(offset) & 32'hffff_fff8, offset[2] ? 8'hf0 : 8'h0f, 0, result, 1);
                raw_access(1, 32'(offset) & 32'hffff_fff8, offset[2] ? 8'hf0 : 8'h0f, '1, result, 1);
            end
        end

        for (int offset = SOURCE; offset < AXES; offset += 4) begin
            if (offset <= COUNT || offset == GEOMETRY || offset == RECORDS || offset >= RAY) begin
                merged = 0;
                for (int lanes = 1; lanes < 16; lanes++) begin
                    value = random_word();
                    write_word(offset, value, 4'(lanes));
                    for (int lane = 0; lane < 4; lane++) begin
                        if (lanes[lane]) begin
                            merged[8*lane +: 8] = value[8*lane +: 8];
                        end
                    end
                    expect_word(offset, merged);
                end
            end
        end

        write_word(AXES, 32'hffff_ffff);
        expect_word(AXES, 32'h3f);
        write_word(AXES, 0, 4'he);
        expect_word(AXES, 32'h3f);
        write_word(IRQ_ENABLE, 1);
        write_word(IRQ_ENABLE, 0, 4'he);
        expect_word(IRQ_ENABLE, 1);
        write_word(IRQ_PENDING, 32'hffff_ffff);
        expect_word(IRQ_PENDING, 0);
        write_word(CONTROL, 32'hffff_ffff, 4'he);
        expect_word(CONTROL, 0);
        write_word(CONTROL, 2);
        expect_word(CONTROL, 2);

        // No enabled bytes, both words of a beat, and a beat address inside a word.
        value = 32'(SOURCE);
        raw_access(1, value, 8'h00, '1, result, 1);
        raw_access(1, value, 8'hff, '0, result, 1);
        raw_access(1, value, 8'h18, '0, result, 1);
        raw_access(1, value + 4, 8'hf0, '0, result, 1);
        expect_word(SOURCE, dut.source);
        check(dut.source != 0 && dut.destination != 0, "an illegal write reaches a register");
