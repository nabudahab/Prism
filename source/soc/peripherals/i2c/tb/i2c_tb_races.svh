// The I2C host and wire-level target check events versus same-edge W1C, including the
// BUS_ERROR of a repeated START with SDA held low, RX publication versus consume, ABORT
// and STOP on expiry.
// Run: make sim source/soc/peripherals/i2c/component.toml BENCH=i2c_tb

    // These predicates select the edge that produces an event. The MMIO beat
    // is otherwise ordinary; no controller state or wire is forced. State
    // names keep alignment independent of the enum's numeric encoding.
    task automatic race_access(input int event_kind, input bit consume_rx = 0);
        bit aligned;
        aligned = 0;
        while (!aligned) begin
            @(negedge clk);
            case (event_kind)
                0: begin
                    aligned = dut.state.name() == "BYTE_END" && !dut.scl_sync[1];
                end

                1: begin
                    aligned = dut.state.name() == "ACK_HIGH" && dut.phase_count == 0 && dut.scl_sync[1];
                end

                2: begin
                    aligned = (dut.busy || dut.active) && dut.watchdog_count == 0;
                end

                default: begin
                    $fatal(1, "unknown race kind");
                end
            endcase
        end
        bus.valid = 1;
        bus.write = !consume_rx;
        bus.address = BASE_ADDRESS + (consume_rx ? 0 : 24);
        bus.byte_enable = 8'hf0;
        bus.write_data = {ALL_EVENTS, 32'b0};
        #1;
        check(bus.ready && !bus.error, "race MMIO accepted");
        @(posedge clk);
        #1;
        @(negedge clk);
        bus.valid = 0;
    endtask

    task automatic race_tests;
        logic [31:0] value;
        configure_fast();
        write_register(IRQ_ENABLE, ALL_EVENTS);
        write_register(TX_DATA, 32'ha4);
        write_register(COMMAND, START | WRITE);
        race_access(0);
        expect_register(IRQ_PENDING, DONE_EVENT);
        check(irq, "DONE event wins simultaneous W1C");
        write_register(COMMAND, STOP);
        finish_command(DONE_EVENT);
        nack_address = 1;
        clear_events();
        write_register(COMMAND, START | WRITE);
        race_access(1);
        expect_register(IRQ_PENDING, NACK_EVENT);
        finish_command(DONE_EVENT | NACK_EVENT, 1);
        check(irq, "NACK event wins simultaneous W1C");
        write_register(COMMAND, ABORT);
        nack_address = 0;
        target_enabled = 0;
        configure_fast(80);
        clear_events();
        fault_scl_low = 1;
        cycles(5);
        write_register(COMMAND, START | WRITE);
        race_access(2);
        expect_register(IRQ_PENDING, DONE_EVENT | TIMEOUT_EVENT);
        check(irq && !scl_low && !sda_low, "timeout event wins W1C and releases bus");
        fault_scl_low = 0;
        target_enabled = 1;
        configure_fast();
        registers[0] = 8'h69;
        register_pointer = 0;
        send_byte(8'ha5, START | WRITE);
        clear_events();
        write_register(COMMAND, READ | NACK);
        race_access(1, 1);
        finish_command(DONE_EVENT, 1);
        read_register(STATUS, value);
        check(value[2], "receive publication wins same-edge RX_DATA consume");
        write_register(COMMAND, READ, 4'hf, 1);
        write_register(COMMAND, ABORT);
        finish_command(DONE_EVENT | ABORTED_EVENT);
        read_register(STATUS, value);
        check(value[2], "ABORT preserves unread RX_VALID");
        expect_register(RX_DATA, 32'h69);
        // ABORT has priority over expiry on its exact edge.
        configure_fast(80);
        clear_events();
        target_enabled = 0;
        fault_scl_low = 1;
        write_register(COMMAND, START | WRITE);
        do begin
            @(negedge clk);
        end while (dut.watchdog_count != 0);
        bus.valid = 1;
        bus.write = 1;
        bus.address = BASE_ADDRESS + 8;
        bus.byte_enable = 8'h0f;
        bus.write_data = {32'b0, ABORT};
        #1;
        check(!bus.error, "ABORT accepted on expiry edge");
        @(posedge clk);
        #1;
        @(negedge clk);
        bus.valid = 0;
        expect_register(IRQ_PENDING, DONE_EVENT | ABORTED_EVENT);
        check(!scl_low && !sda_low, "ABORT expiry priority releases outputs");
        fault_scl_low = 0;
        target_enabled = 1;
        cycles(5);
        configure_fast(400);
        send_byte(8'ha4, START | WRITE);
        clear_events();
        // A legal command on the held-bus expiry edge refreshes the deadline.
        do begin
            @(negedge clk);
        end while (dut.watchdog_count != 0);
        bus.valid = 1;
        bus.write = 1;
        bus.address = BASE_ADDRESS + 8;
        bus.byte_enable = 8'h0f;
        bus.write_data = {32'b0, STOP};
        #1;
        check(!bus.error, "STOP accepted on held-bus expiry edge");
        @(posedge clk);
        #1;
        @(negedge clk);
        bus.valid = 0;
        finish_command(DONE_EVENT);
        // A repeated START that finds SDA held low reports BUS_ERROR on the
        // edge of a W1C of every event; DONE and BUS_ERROR stay pending.
        configure_fast();
        send_byte(8'ha4, START | WRITE);
        fault_sda_low = 1;
        cycles(5);
        clear_events();
        write_register(COMMAND, START | WRITE);
        // Each ready edge accepts another clear. Stop on the IRQ edge so
        // software can read both events before issuing another clear.
        bus.valid = 1;
        bus.write = 1;
        bus.address = BASE_ADDRESS + (IRQ_PENDING & ~7);
        bus.byte_enable = 8'hf0;
        bus.write_data = {ALL_EVENTS, 32'b0};
        check(!irq, "repeated START begins with cleared events");
        do begin
            #1;
            check(bus.ready && !bus.error, "IRQ_PENDING clear accepted");
            @(negedge clk);
        end while (!irq);
        bus.valid = 0;
        expect_register(IRQ_PENDING, DONE_EVENT | BUS_ERROR_EVENT);
        check(irq && !scl_low && !sda_low, "BUS_ERROR event wins W1C and releases bus");
        fault_sda_low = 0;
    endtask
