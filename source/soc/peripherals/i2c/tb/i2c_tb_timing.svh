// The I2C host and wire-level target check SCL widths for symmetric and asymmetric
// dividers, setup and hold, stretching of the first bit and of a write's ACK clock,
// STATUS.SCL while stretched, and capture of DIVIDER, TIMEOUT and TX_DATA, including
// the owned-gap deadline after TIMEOUT changes during the byte.
// Run: make sim source/soc/peripherals/i2c/component.toml BENCH=i2c_tb

    task automatic timing_tests;
        logic [31:0] value;
        int started;
        int elapsed;
        int rises_before;
        int periods [4];
        int lows [4] = '{500, 130, 40, 200};
        int highs [4] = '{500, 120, 200, 40};
        // Mode 0: 500/500 = 100 kHz nominal at 100 MHz.
        // Mode 1: 130/120 = 400 kHz nominal.
        // Mode 2: 40/200, so each phase's width shows which DIVIDER half timed it.
        // Mode 3: 200/40, the same check with the halves exchanged.
        for (int mode = 0; mode < 4; mode++) begin
            minimum_low = lows[mode];
            minimum_high = highs[mode];
            // UM10204 data setup: 250 ns standard, 100 ns fast at 10 ns/clk.
            minimum_setup = mode == 0 ? 25 : 10;
            write_register(DIVIDER, {16'(minimum_high), 16'(minimum_low)});
            write_register(TIMEOUT, 100000);
            last_rise = 0;
            last_fall = 0;
            timing_check = 1;
            send_byte(8'ha4, START | WRITE);
            periods[mode] = measured_period;
            check(periods[mode] >= minimum_low + minimum_high &&
                  periods[mode] <= minimum_low + minimum_high + 16, "wire period includes bounded synchronization overhead");
            if (mode < 2) begin
                check(periods[mode] >= (mode == 0 ? 1000 : 250), "bus rate remains at or below selected mode");
            end
            send_byte(8'ha4, START | WRITE);
            write_register(COMMAND, STOP);
            finish_command(DONE_EVENT);
            timing_check = 0;
        end
        $display("TIMING: 100MHz wire periods standard=%0d fast=%0d asymmetric=%0d/%0d cycles",
                 periods[0], periods[1], periods[2], periods[3]);
        configure_fast();
        clear_events();
        fork
            begin
                @(negedge scl);
                fault_scl_low = 1;
                wait (!scl_low);
                cycles(45);
                check(!scl, "target stretching holds resolved SCL low");
                fault_scl_low = 0;
            end
            begin
                write_register(TX_DATA, 32'ha4);
                write_register(COMMAND, START | WRITE | STOP);
                finish_command(DONE_EVENT);
            end
        join
        check(observed_bytes[observed_count - 1] == 8'ha4, "stretched address decoded correctly");
        // While a target holds SCL low after the controller releases it,
        // STATUS shows BUSY, ACTIVE, SCL low and SDA high for address bit 7.
        clear_events();
        write_register(TX_DATA, 32'ha4);
        write_register(COMMAND, START | WRITE | STOP);
        @(negedge scl);
        fault_scl_low = 1;
        wait (!scl_low);
        cycles(10);
        read_register(STATUS, value);
        check(value == 32'h23, $sformatf("STATUS during stretch expected=00000023 got=%08x", value));
        fault_scl_low = 0;
        finish_command(DONE_EVENT);
        // A target stretches the ACK clock of a transmitted byte. After its
        // release SCL stays high for HIGH_CYCLES (40) before the next fall.
        write_register(DIVIDER, 32'h0028_0008);
        clear_events();
        rises_before = rising_count;
        write_register(TX_DATA, 32'ha4);
        write_register(COMMAND, START | WRITE);
        wait (rising_count == rises_before + 8);
        @(negedge scl);
        fault_scl_low = 1;
        wait (!scl_low);
        cycles(45);
        check(!scl, "target stretching holds the ACK clock low");
        fault_scl_low = 0;
        started = cycle_count;
        @(negedge scl);
        check(cycle_count - started >= 40, "stretched ACK clock stays high for HIGH_CYCLES after release");
        finish_command(DONE_EVENT, 1);
        clear_events();
        write_register(COMMAND, STOP);
        finish_command(DONE_EVENT);
        check(observed_bytes[observed_count - 1] == 8'ha4, "address with stretched ACK decoded correctly");
        // Register writes during execution affect the following command only.
        write_register(DIVIDER, 32'h0014_0014);
        write_register(TIMEOUT, 5000);
        clear_events();
        write_register(TX_DATA, 32'ha4);
        write_register(COMMAND, START | WRITE | STOP);
        minimum_low = 20;
        minimum_high = 20;
        minimum_setup = 4;
        last_rise = 0;
        last_fall = 0;
        timing_check = 1;
        write_register(DIVIDER, 32'h0004_0004);
        write_register(TIMEOUT, 16);
        write_register(TX_DATA, 32'h5a);
        write_register(COMMAND, START | WRITE, 4'hf, 1);
        finish_command(DONE_EVENT);
        timing_check = 0;
        check(measured_period >= 40, "DIVIDER snapshot survives mid-command change");
        check(observed_bytes[observed_count - 1] == 8'ha4, "TX snapshot and busy rejection preserve one original byte");
        expect_register(DIVIDER, 32'h0004_0004);
        expect_register(TIMEOUT, 16);
        clear_events();
        write_register(COMMAND, START | WRITE | STOP);
        finish_command(DONE_EVENT | TIMEOUT_EVENT);
        // A longer TIMEOUT written after launch cannot extend the captured deadline.
        configure_fast(80);
        target_enabled = 0;
        fault_scl_low = 1;
        cycles(5);
        clear_events();
        write_register(COMMAND, START | WRITE);
        started = cycle_count;
        write_register(TIMEOUT, 10000);
        finish_command(DONE_EVENT | TIMEOUT_EVENT);
        elapsed = cycle_count - started;
        check(elapsed >= 75 && elapsed < 100, "command TIMEOUT snapshot bounds stuck line");
        fault_scl_low = 0;
        target_enabled = 1;
        read_register(STATUS, value);
        check(!value[1], "timeout relinquishes ownership");
        // TIMEOUT shortened while a byte without STOP runs leaves the owned
        // gap after it on the command's captured 1000-cycle deadline.
        configure_fast(1000);
        clear_events();
        write_register(IRQ_ENABLE, DONE_EVENT);
        write_register(TX_DATA, 32'ha4);
        write_register(COMMAND, START | WRITE);
        write_register(TIMEOUT, 16);
        wait (irq);
        started = cycle_count;
        write_register(IRQ_ENABLE, 0);
        cycles(900);
        read_register(STATUS, value);
        check(cycle_count - started < 1000, "gap check precedes the captured deadline");
        check(value[1], "shortened TIMEOUT leaves the owned gap on its captured deadline");
        cycles(200);
        read_register(STATUS, value);
        check(cycle_count - started > 1010, "gap check follows the captured deadline");
        check(!value[0] && !value[1], "captured gap deadline expires");
        expect_register(IRQ_PENDING, DONE_EVENT | TIMEOUT_EVENT);
        check(!scl_low && !sda_low, "gap timeout releases outputs");
        expect_register(TIMEOUT, 16);
    endtask
