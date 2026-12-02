// The I2C host and wire-level target check stuck-line timeouts, RECOVER, recovery
// low widths under a slow SCL fall, bus-free waits and BUSY without ACTIVE while another
// participant holds SCL low before START, software-gap timeout with and without a staged
// TX_DATA write, ABORT/reset mid-command, BUS_ERROR, and a read ACK and NACK under a slow SCL fall.
// Run: make sim source/soc/peripherals/i2c/component.toml BENCH=i2c_tb

    task automatic fault_tests;
        logic [31:0] value;
        int rises_before;
        int stops_before;
        int starts_before;
        int released_at;
        int acks_before;
        configure_fast(400);
        target_enabled = 0;
        for (int line_mode = 0; line_mode < 2; line_mode++) begin
            // line_mode=0 holds SCL; line_mode=1 holds SDA before START.
            fault_scl_low = line_mode == 0;
            fault_sda_low = line_mode == 1;
            cycles(5);
            clear_events();
            write_register(COMMAND, START | WRITE | STOP);
            finish_command(DONE_EVENT | TIMEOUT_EVENT);
            fault_scl_low = 0;
            fault_sda_low = 0;
            cycles(5);
        end
        configure_fast();
        clear_events();
        fault_sda_low = 1;
        cycles(5);
        rises_before = rising_count;
        stops_before = wire_stop_count;
        fork
            begin
                repeat (9) begin
                    @(posedge scl);
                end
                @(negedge scl);
                fault_sda_low = 0;
            end
            begin
                write_register(COMMAND, RECOVER);
                finish_command(DONE_EVENT);
            end
        join
        check(rising_count - rises_before == 10, "recovery has nine pulses followed by STOP rising edge");
        check(wire_stop_count == stops_before + 1, "recovery emits a physical STOP after nine pulses");
        check(scl && sda, "successful recovery frees both wires");
        // LOW_CYCLES times each recovery low phase from the observed SCL low.
        // A 120-ns fall (within UM10204's 300-ns limit) delays that
        // observation; every wire low phase still lasts LOW_CYCLES.
        write_register(DIVIDER, 32'h0028_0028);
        clear_events();
        scl_fall_cycles = 12;
        minimum_low = 40;
        minimum_high = 40;
        minimum_setup = 0;
        last_rise = 0;
        last_fall = 0;
        timing_check = 1;
        fault_sda_low = 1;
        cycles(5);
        rises_before = rising_count;
        fork
            begin
                repeat (9) begin
                    @(posedge scl);
                end
                @(negedge scl);
                fault_sda_low = 0;
            end
            begin
                write_register(COMMAND, RECOVER);
                finish_command(DONE_EVENT);
            end
        join
        timing_check = 0;
        scl_fall_cycles = 0;
        check(rising_count - rises_before == 10, "slow-fall recovery has nine pulses and a STOP rising edge");
        check(scl && sda, "slow-fall recovery frees both wires");
        configure_fast();
        for (int line_mode = 0; line_mode < 2; line_mode++) begin
            configure_fast(800);
            clear_events();
            fault_scl_low = line_mode == 0;
            fault_sda_low = line_mode == 1;
            cycles(5);
            write_register(COMMAND, RECOVER);
            finish_command(DONE_EVENT | TIMEOUT_EVENT);
            fault_scl_low = 0;
            fault_sda_low = 0;
            cycles(5);
        end
        target_enabled = 1;
        // Another participant holds SCL low with SDA high, so the bus is not
        // free: START waits without driving either line, then follows the
        // release by at least LOW_CYCLES of bus-free time.
        configure_fast();
        clear_events();
        fault_scl_low = 1;
        cycles(5);
        write_register(TX_DATA, 32'ha4);
        write_register(COMMAND, START | WRITE);
        repeat (300) begin
            cycles(1);
            check(!scl_low && !sda_low, "START drives no line while another participant holds SCL low");
        end
        expect_register(IRQ_PENDING, 0);
        read_register(STATUS, value);
        check(value[0] && !value[1], "accepted START is BUSY without ACTIVE before the wire START");
        starts_before = start_count;
        released_at = cycle_count;
        fault_scl_low = 0;
        finish_command(DONE_EVENT, 1);
        check(start_count == starts_before + 1, "START follows the release of a held SCL");
        // 8 is configure_fast's LOW_CYCLES.
        check(start_cycle - released_at >= 8, "START waits LOW_CYCLES of bus-free time after SCL release");
        clear_events();
        write_register(COMMAND, STOP);
        finish_command(DONE_EVENT);
        configure_fast(1000);
        send_byte(8'ha4, START | WRITE);
        write_register(TIMEOUT, 100000);
        write_register(IRQ_PENDING, ALL_EVENTS);
        released_at = cycle_count;
        cycles(1005);
        read_register(STATUS, value);
        check(!value[0] && !value[1], "held-bus software gap expires captured timeout");
        expect_register(IRQ_PENDING, DONE_EVENT | TIMEOUT_EVENT);
        check(!scl_low && !sda_low && cycle_count - released_at >= 1000, "held-bus timeout releases outputs");
        // Staging TX_DATA shortly before the gap deadline issues no command,
        // so the gap still expires 1000 cycles after the byte ends.
        configure_fast(1000);
        clear_events();
        write_register(IRQ_ENABLE, DONE_EVENT);
        write_register(TX_DATA, 32'ha4);
        write_register(COMMAND, START | WRITE);
        wait (irq);
        released_at = cycle_count;
        write_register(IRQ_ENABLE, 0);
        cycles(940);
        write_register(TX_DATA, 32'h5a);
        read_register(STATUS, value);
        check(cycle_count - released_at < 1000, "gap check precedes the captured deadline");
        check(value[1], "software gap stays owned before its captured deadline");
        cycles(100);
        read_register(STATUS, value);
        check(cycle_count - released_at > 1010, "gap check follows the captured deadline");
        check(!value[0] && !value[1], "staged TX_DATA leaves the software-gap deadline");
        expect_register(IRQ_PENDING, DONE_EVENT | TIMEOUT_EVENT);
        check(!scl_low && !sda_low, "gap timeout after staging releases outputs");
        expect_register(TX_DATA, 32'h5a);
        clear_events();
        write_register(COMMAND, START | WRITE);
        cycles(20);
        write_register(COMMAND, ABORT);
        finish_command(DONE_EVENT | ABORTED_EVENT);
        reset_controller();
        configure_fast();
        write_register(TX_DATA, 32'ha4);
        write_register(COMMAND, START | WRITE);
        cycles(20);
        reset_controller();
        expect_register(STATUS, IDLE_STATUS);
        expect_register(IRQ_PENDING, 0);
        expect_register(DIVIDER, 32'h01f4_01f4);
        // A completed receive byte survives a STOP that cannot release SDA.
        configure_fast(1000);
        registers[0] = 8'hb7;
        register_pointer = 0;
        send_byte(8'ha5, START | WRITE);
        clear_events();
        fork
            begin
                // Wait for the target to sample our final NACK, then hold SDA
                // during STOP; data and its ninth clock have already completed.
                wait (read_ack_count == 1);
                @(negedge scl);
                fault_sda_low = 1;
            end
            begin
                write_register(COMMAND, READ | NACK | STOP);
                finish_command(DONE_EVENT | TIMEOUT_EVENT);
            end
        join
        read_register(STATUS, value);
        check(value[2], "STOP timeout preserves received valid byte");
        expect_register(RX_DATA, 32'hb7);
        fault_sda_low = 0;
        cycles(5);
        configure_fast();
        send_byte(8'ha4, START | WRITE);
        reset_controller();
        expect_register(STATUS, IDLE_STATUS);
        expect_register(IRQ_PENDING, 0);
        expect_register(IRQ_ENABLE, 0);
        // A target that keeps SDA low blocks repeated START and loses ownership.
        configure_fast();
        send_byte(8'ha4, START | WRITE);
        fault_sda_low = 1;
        cycles(5);
        clear_events();
        write_register(COMMAND, START | WRITE);
        finish_command(DONE_EVENT | BUS_ERROR_EVENT);
        fault_sda_low = 0;
        cycles(5);
        // Force SDA low only after START so a transmitted one loses contention.
        configure_fast();
        clear_events();
        target_enabled = 0;
        write_register(TX_DATA, 32'hff);
        fork
            begin
                @(negedge scl);
                fault_sda_low = 1;
            end
            begin
                write_register(COMMAND, START | WRITE);
                finish_command(DONE_EVENT | BUS_ERROR_EVENT);
            end
        join
        fault_sda_low = 0;
        // A 120-ns SCL fall delays the observed low. The first read's final
        // data bit is one, which leaves SDA high, so its ACK must wait for the
        // fall or it creates a START. The fall delay changes only while SCL is
        // released, so the model never raises a held SCL.
        target_enabled = 1;
        cycles(5);
        configure_fast();
        registers[8'h40] = 8'hc3;
        register_pointer = 8'h40;
        scl_fall_cycles = 12;
        send_byte(8'ha5, START | WRITE);
        starts_before = start_count;
        stops_before = stop_count;
        acks_before = read_ack_count;
        clear_events();
        write_register(COMMAND, READ);
        finish_command(DONE_EVENT, 1);
        check(start_count == starts_before && stop_count == stops_before, "slow-fall read ACK creates no START or STOP");
        check(read_ack_count == acks_before + 1 && observed_read_acks[acks_before], "slow-fall read ACK drives SDA low");
        expect_register(RX_DATA, 32'hc3);
        clear_events();
        write_register(COMMAND, READ | NACK | STOP);
        finish_command(DONE_EVENT);
        scl_fall_cycles = 0;
        check(start_count == starts_before && stop_count == stops_before + 1, "slow-fall read ends with one STOP");
        check(read_ack_count == acks_before + 2 && !observed_read_acks[acks_before + 1], "slow-fall final read NACKs");
        expect_register(RX_DATA, 32'h41);
    endtask
