// Check refused and empty starts, registers protected while BUSY, a stop that keeps
// the finished records, a restart that resumes, and the interrupt level.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb

        reset_case("control");
        write_random_ray(1000.0);
        write_word(IRQ_ENABLE, 1);

        trial = "refused start";
        for (int misaligned = 0; misaligned < 2; misaligned++) begin
            start(32'h8000_0100 + (misaligned == 0 ? 4 : 0), 32'h8000_1000 + (misaligned == 1 ? 4 : 0), 1, 0);
            await_stop(32'h10, 0, 1);
            check(irq && reads == 0, "a refused start raises irq and issues no beat");
            write_word(STATUS, 32'h10);
            check(!irq, "W1C clears irq");
        end

        trial = "empty start";
        start(32'h8000_0100, 32'h8000_1000, 0, 0);
        await_stop(2, 0, 0);
        check(irq && reads == 0, "an empty start raises irq and issues no beat");
        write_word(IRQ_ENABLE, 0);
        check(!irq, "IRQ_ENABLE masks irq");
        expect_word(IRQ_PENDING, 1);
        write_word(STATUS, 2, 4'he);
        expect_word(STATUS, 2);

        trial = "stop and restart";
        fill(32'h8000_0100, 4, 0, 32);
        wait_cycles = 20;
        start(32'h8000_0100, 32'h8000_1000, 4, 0);
        wait (reads == 14);
        for (int offset = SOURCE; offset <= AXES; offset += 4) begin
            if (offset <= COUNT || offset >= RAY) begin
                read_word(offset, value);
                write_word(offset, ~value);
                expect_word(offset, value);
            end
        end
        write_word(CONTROL, 3);
        expect_word(CONTROL, 1);
        write_word(CONTROL, 0, 4'he);
        expect_word(CONTROL, 1);
        write_word(CONTROL, 2);
        expect_word(CONTROL, 0);
        expect_word(STATUS, 1);
        await_stop(0, 2, 2);
        check(reads == 24 && writes == 6, "a stop finishes the record being read and starts no other");
        write_word(CONTROL, 1);
        await_stop(2, 4, 0);
        check_boxes(32'h8000_0100, 32'h8000_1000, 4);
