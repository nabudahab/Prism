// The I2C host and wire-level target check multi-byte write, repeated START, read
// ACK/NACK, RX_VALID, NACK events and masking, LAST_NACK across a STOP-only command,
// READ with NACK in an owned gap, gap expiry with an unread byte, and RECOVER with an
// unread byte on a released bus and in an owned gap.
// Run: make sim source/soc/peripherals/i2c/component.toml BENCH=i2c_tb

    task automatic transaction_tests;
        logic [31:0] value;
        logic [63:0] unused;
        int bytes_before;
        int starts_before;
        int stops_before;
        int acks_before;
        int rises_before;
        configure_fast();
        registers[8'h20] = 8'ha5;
        registers[8'h21] = 8'h3c;
        send_byte(8'ha4, START | WRITE);
        send_byte(8'h10, WRITE);
        send_byte(8'hd6, WRITE);
        send_byte(8'h29, WRITE | STOP);
        check(observed_count == 4 && observed_bytes[0] == 8'ha4 && observed_bytes[1] == 8'h10 &&
              observed_bytes[2] == 8'hd6 && observed_bytes[3] == 8'h29, "target decodes multi-byte write");
        check(registers[8'h10] == 8'hd6 && registers[8'h11] == 8'h29, "target register writes");
        check(start_count == 1 && stop_count == 1, "one START/STOP per multi-byte write");
        // An idle MMIO port after completion must not replay the command.
        bytes_before = observed_count;
        cycles(500);
        check(observed_count == bytes_before && start_count == 1 && stop_count == 1, "no duplicate command");
        send_byte(8'ha4, START | WRITE);
        send_byte(8'h20, WRITE);
        starts_before = start_count;
        stops_before = stop_count;
        send_byte(8'ha5, START | WRITE);
        check(start_count == starts_before + 1 && stop_count == stops_before, "repeated START has no intervening STOP");
        clear_events();
        write_register(COMMAND, READ);
        finish_command(DONE_EVENT, 1);
        read_register(STATUS, value);
        check(value[2], "first read publishes RX_VALID");
        read_register(RX_DATA, value, 4'b0010);
        check(value[7:0] == 8'ha5, "RX data value with non-consuming lane");
        read_register(STATUS, value);
        check(value[2], "RX read without byte zero preserves RX_VALID");
        write_register(COMMAND, READ, 4'hf, 1);
        access_beat(0, BASE_ADDRESS, 0, 0, 1, unused);
        access_beat(0, BASE_ADDRESS, 8'hf1, 0, 1, unused);
        read_register(STATUS, value);
        check(value[2], "rejected RX accesses preserve unread byte");
        read_register(RX_DATA, value);
        check(value == 32'ha5, "first received byte");
        read_register(STATUS, value);
        check(!value[2], "RX byte-zero read consumes valid");
        clear_events();
        write_register(COMMAND, READ | NACK | STOP);
        finish_command(DONE_EVENT);
        expect_register(RX_DATA, 32'h3c);
        check(read_ack_count == 2 && observed_read_acks[0] && !observed_read_acks[1], "intermediate ACK and final NACK on wires");
        send_byte(8'ha4, START | WRITE);
        clear_events();
        stops_before = stop_count;
        write_register(COMMAND, STOP);
        finish_command(DONE_EVENT);
        check(stop_count == stops_before + 1, "STOP-only command emits STOP");
        nack_address = 1;
        stops_before = stop_count;
        send_byte(8'ha4, START | WRITE | STOP, DONE_EVENT | NACK_EVENT);
        check(stop_count == stops_before + 1, "address NACK still emits selected STOP");
        read_register(STATUS, value);
        check(value[3], "address NACK sets LAST_NACK");
        check(!irq, "masked NACK does not assert IRQ");
        write_register(IRQ_ENABLE, NACK_EVENT);
        check(irq, "sticky masked NACK asserts when enabled");
        write_register(IRQ_PENDING, NACK_EVENT);
        check(!irq, "W1C removes enabled NACK IRQ");
        expect_register(IRQ_PENDING, DONE_EVENT);
        nack_address = 0;
        send_byte(8'ha4, START | WRITE);
        read_register(STATUS, value);
        check(!value[3], "successful write clears LAST_NACK");
        nack_data_index = 0;
        stops_before = stop_count;
        send_byte(8'h44, WRITE | STOP, DONE_EVENT | NACK_EVENT);
        check(stop_count == stops_before + 1, "data NACK still emits selected STOP");
        check(irq, "data NACK asserts enabled IRQ");
        write_register(IRQ_ENABLE, 0);
        check(!irq, "masking pending IRQ deasserts output");
        expect_register(IRQ_PENDING, DONE_EVENT | NACK_EVENT);
        nack_data_index = -1;
        // Pending events survive acceptance of the next command.
        write_register(TX_DATA, 32'ha4);
        write_register(COMMAND, START | WRITE | STOP);
        expect_register(IRQ_PENDING, DONE_EVENT | NACK_EVENT);
        finish_command(DONE_EVENT | NACK_EVENT);
        // Only the next WRITE clears LAST_NACK; a STOP-only command keeps it.
        nack_address = 1;
        send_byte(8'ha4, START | WRITE, DONE_EVENT | NACK_EVENT);
        nack_address = 0;
        read_register(STATUS, value);
        check(value[3], "address NACK without STOP sets LAST_NACK");
        clear_events();
        write_register(COMMAND, STOP);
        finish_command(DONE_EVENT);
        read_register(STATUS, value);
        check(value[3], "STOP-only command preserves LAST_NACK");
        // READ with NACK and no STOP releases SDA on the ninth clock and keeps
        // ownership. An unread byte leaves the gap deadline running, and its
        // expiry keeps the byte. 1000 is the captured TIMEOUT.
        configure_fast(1000);
        registers[8'h30] = 8'h96;
        send_byte(8'ha4, START | WRITE);
        send_byte(8'h30, WRITE);
        send_byte(8'ha5, START | WRITE);
        acks_before = read_ack_count;
        stops_before = stop_count;
        clear_events();
        write_register(COMMAND, READ | NACK);
        finish_command(DONE_EVENT, 1);
        check(read_ack_count == acks_before + 1 && !observed_read_acks[acks_before],
              "READ with NACK and no STOP leaves SDA high on the ninth clock");
        check(stop_count == stops_before, "READ without STOP sends no STOP");
        cycles(1005);
        read_register(STATUS, value);
        check(!value[0] && !value[1], "unread byte leaves the software-gap deadline running");
        check(value[2], "software-gap timeout preserves the unread byte");
        expect_register(IRQ_PENDING, DONE_EVENT | TIMEOUT_EVENT);
        check(!scl_low && !sda_low, "software-gap timeout releases outputs");
        // RECOVER on the released bus leaves the unread byte in RX_DATA.
        clear_events();
        write_register(COMMAND, RECOVER);
        finish_command(DONE_EVENT);
        read_register(STATUS, value);
        check(value[2], "RECOVER preserves RX_VALID");
        expect_register(RX_DATA, 32'h96);
        // RECOVER requires only BUSY clear. In an owned gap it clocks nine
        // pulses from the held-low SCL, then STOP ends ACTIVE.
        send_byte(8'ha4, START | WRITE);
        rises_before = rising_count;
        stops_before = wire_stop_count;
        clear_events();
        write_register(COMMAND, RECOVER);
        finish_command(DONE_EVENT);
        check(rising_count - rises_before == 10, "owned-gap RECOVER has nine pulses followed by STOP rising edge");
        check(wire_stop_count == stops_before + 1, "owned-gap RECOVER emits one physical STOP");
    endtask
