// CASE="peripheral_watchdog": complete SoC, blocking debug stimulus and digital
// pad models check WATCHDOG register/decode behavior through MMIO CDC.
// Feed and warning traverse the SoC; expiry resets its control state while
// preserving the board-domain cause until firmware W1C or board reset.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=peripheral_watchdog

task automatic run_scenario;
    localparam logic [31:0] WD = `BENCH_WATCHDOG_BASE;
    localparam logic [31:0] IC = `BENCH_IRQ_BASE;
    logic [31:0] before_feed;
    logic [31:0] after_feed;
    write32(WD + 4, 2000); // TIMEOUT: 20 us at the 100-MHz peripheral clock
    write32(WD + 8, 1000); // PRETIMEOUT: 10 us of remaining time
    write32(WD + 24, 3); // IRQ_ENABLE: warning and expiry
    write32(IC + 4, `BENCH_IRQ_WATCHDOG_MASK); // controller ENABLE
    write32(WD, 3); // CONTROL.ENABLE | CONTROL.RESET_ENABLE
    repeat (600) begin // six microseconds before the feed
        @(negedge peripheral_clk);
    end
    read32(WD + 12, before_feed); // COUNT
    write32(WD + 16, 32'h51f15eed); // FEED full-word key
    read32(WD + 12, after_feed);
    assert (after_feed > before_feed && !watchdog_reset_request) else begin
        $fatal(1, "Watchdog feed failed through MMIO CDC");
    end
    repeat (1100) begin // cross the warning threshold after the reload
        @(negedge peripheral_clk);
    end
    expect32(WD + 28, 1); // IRQ_PENDING.PRETIMEOUT
    expect32(IC, `BENCH_IRQ_WATCHDOG_MASK);
    assert (system_tb.peripheral_watchdog.dut.core_external_irq) else begin
        $fatal(1, "Watchdog warning failed to reach the CPU domain");
    end
    expect32(IC + 24, `BENCH_IRQ_WATCHDOG_CLAIM_ID);
    write32(WD + 28, 1);
    write32(IC + 24, `BENCH_IRQ_WATCHDOG_CLAIM_ID);
    wait (!system_tb.peripheral_watchdog.dut.cpu_n_rst);
    wait (system_tb.peripheral_watchdog.dut.cpu_n_rst && system_tb.peripheral_watchdog.dut.device_n_rst);
    repeat (4) begin
        @(negedge clk);
    end
    expect32(WD + 20, 0); // STATUS resets with the SoC
    expect32(WD + 12, 0);
    expect32(WD + 28, 0);
    expect32(WD + 32, 1); // RESET_CAUSE survives the watchdog reset
    expect32(IC + 4, 0);
    write32(WD + 32, 1);
    expect32(WD + 32, 0);
    @(negedge clk);
    debug_control = 0;
    n_rst = 0;
    repeat (4) begin
        @(negedge clk);
    end
    debug_control = 1;
    n_rst = 1;
    expect32(WD + 20, 0);
    assert (!watchdog_reset_request && !system_tb.peripheral_watchdog.dut.core_external_irq) else begin
        $fatal(1, "Watchdog reset state or CPU IRQ crossing failed");
    end
endtask
