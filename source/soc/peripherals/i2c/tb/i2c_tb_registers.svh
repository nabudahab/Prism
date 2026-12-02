// The I2C host and wire-level target check reset values, IRQ_ENABLE field readback, lane
// merges for every DIVIDER mask, clamps, rejected beats and commands, ABORT while busy.
// Run: make sim source/soc/peripherals/i2c/component.toml BENCH=i2c_tb

    task automatic register_tests;
        logic [31:0] value;
        logic [63:0] unused;
        logic [31:0] lane_mask; // bytes a DIVIDER write mask selects
        int starts_before;
        expect_register(DIVIDER, 32'h01f4_01f4);
        expect_register(TIMEOUT, 1000000);
        expect_register(STATUS, IDLE_STATUS);
        expect_register(COMMAND, 0);
        expect_register(IRQ_ENABLE, 0);
        write_register(DIVIDER, 0);
        expect_register(DIVIDER, 32'h0004_0004);
        write_register(DIVIDER, 32'h1234_5678);
        write_register(DIVIDER, 32'h00ab_00cd, 4'b0101);
        expect_register(DIVIDER, 32'h12ab_56cd);
        // Every byte-lane mask replaces exactly its enabled DIVIDER bytes;
        // neither field falls below 4, so no clamp applies.
        for (int mask = 1; mask < 16; mask++) begin
            for (int lane = 0; lane < 4; lane++) begin
                lane_mask[8*lane +: 8] = {8{mask[lane]}};
            end
            write_register(DIVIDER, 32'h1234_5678);
            write_register(DIVIDER, 32'h9abc_def0, 4'(mask));
            expect_register(DIVIDER, (32'h1234_5678 & ~lane_mask) | (32'h9abc_def0 & lane_mask));
        end
        // A merge that clamps one field leaves the other field's bytes intact.
        write_register(DIVIDER, 32'h0100_0100);
        write_register(DIVIDER, 0, 4'b0010);
        expect_register(DIVIDER, 32'h0100_0004);
        write_register(DIVIDER, 32'h0100_0100);
        write_register(DIVIDER, 0, 4'b1000);
        expect_register(DIVIDER, 32'h0004_0100);
        expect_register(TIMEOUT, 1000000);
        write_register(TIMEOUT, 0);
        expect_register(TIMEOUT, 16);
        write_register(TIMEOUT, 32'h1234_5678);
        write_register(TIMEOUT, 32'h00ab_00cd, 4'b0101);
        expect_register(TIMEOUT, 32'h12ab_56cd);
        write_register(TX_DATA, 32'ha4);
        write_register(TX_DATA, 32'hffff_ff00, 4'b1110);
        expect_register(TX_DATA, 32'ha4);
        write_register(IRQ_ENABLE, ALL_EVENTS, 4'b0010);
        expect_register(IRQ_ENABLE, 0);
        // Each event's enable reads back in its own field position.
        for (int event_bit = 0; event_bit < 5; event_bit++) begin
            write_register(IRQ_ENABLE, 32'(1) << event_bit);
            expect_register(IRQ_ENABLE, 32'(1) << event_bit);
        end
        write_register(IRQ_ENABLE, DONE_EVENT | TIMEOUT_EVENT | ABORTED_EVENT);
        expect_register(IRQ_ENABLE, DONE_EVENT | TIMEOUT_EVENT | ABORTED_EVENT);
        write_register(IRQ_ENABLE, NACK_EVENT | BUS_ERROR_EVENT);
        expect_register(IRQ_ENABLE, NACK_EVENT | BUS_ERROR_EVENT);
        write_register(IRQ_ENABLE, 0);
        expect_register(IRQ_ENABLE, 0);
        write_register(COMMAND, START | WRITE, 4'b0010);
        expect_register(STATUS, IDLE_STATUS);
        starts_before = start_count;
        access_beat(1, BASE_ADDRESS, 0, 64'hffff_ffff_ffff_ffff, 1, unused);
        access_beat(1, BASE_ADDRESS, 8'h11, 64'hffff_ffff_ffff_ffff, 1, unused);
        access_beat(0, BASE_ADDRESS, 0, 0, 1, unused);
        access_beat(0, BASE_ADDRESS, 8'hff, 0, 1, unused);
        access_beat(1, BASE_ADDRESS + 32, 8'h0f, 0, 1, unused);
        access_beat(0, BASE_ADDRESS - 8, 8'hf0, 0, 1, unused);
        access_beat(1, BASE_ADDRESS + 32'h100, 8'h0f, 0, 1, unused);
        access_beat(1, BASE_ADDRESS + 4, 8'h0f, 0, 1, unused);
        write_register(RX_DATA, 123, 4'hf, 1);
        write_register(STATUS, 123, 4'hf, 1);
        for (int command_value = 0; command_value < 256; command_value++) begin
            if (command_value != int'(ABORT) && command_value != int'(RECOVER) &&
                command_value != int'(START | WRITE) && command_value != int'(START | WRITE | STOP)) begin
                write_register(COMMAND, 32'(command_value), 4'hf, 1);
            end
        end
        expect_register(TX_DATA, 32'ha4);
        expect_register(IRQ_PENDING, 0);
        check(start_count == starts_before && !scl_low && !sda_low, "invalid accesses cause no wire effects");
        configure_fast();
        write_register(COMMAND, START | WRITE);
        write_register(COMMAND, WRITE, 4'hf, 1);
        write_register(COMMAND, RECOVER, 4'hf, 1);
        write_register(COMMAND, ABORT);
        finish_command(DONE_EVENT | ABORTED_EVENT);
        read_register(STATUS, value);
        check(!value[0] && !value[1], "ABORT accepted while busy");
    endtask
