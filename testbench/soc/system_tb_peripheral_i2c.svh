// CASE="peripheral_i2c": complete SoC, blocking debug stimulus and digital
// pad models check I2C register/decode behavior through MMIO CDC.
// Resolved open-drain feedback represents an unattached target, then a stuck
// SCL line. NACK, recovery and timeout exercise the complete SoC IRQ path.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=peripheral_i2c

task automatic wait_i2c_idle;
    logic [31:0] status;
    status = 1;
    for (int poll = 0; poll < 2000 && status[0]; poll++) begin
        read32(`BENCH_I2C_BASE + 12, status); // STATUS.BUSY
    end
    assert (!status[0]) else begin
        $fatal(1, "I2C command failed to finish within the scenario budget");
    end
endtask

task automatic run_scenario;
    localparam logic [31:0] I2C = `BENCH_I2C_BASE;
    localparam logic [31:0] IC = `BENCH_IRQ_BASE;
    write32(I2C + 16, 32'h01f401f4); // 500/500 bus clocks targets 100-kHz SCL
    write32(I2C + 20, 100000); // TIMEOUT: 1 ms at 100 MHz
    write32(I2C + 24, 31); // all five IRQ event enables
    write32(IC + 4, `BENCH_IRQ_I2C_MASK);
    write32(I2C, 32'ha0); // 7-bit target 0x50, write direction
    write32(I2C + 8, 7); // COMMAND.START | WRITE | STOP
    wait_i2c_idle();
    expect32(I2C + 28, 3); // DONE and NACK from an unattached target
    expect32(I2C + 12, 32'h38); // synchronized lines high, LAST_NACK, inactive
    expect32(IC, `BENCH_IRQ_I2C_MASK);
    assert (system_tb.peripheral_i2c.dut.core_external_irq) else begin
        $fatal(1, "I2C NACK IRQ failed to reach the CPU domain");
    end
    expect32(IC + 24, `BENCH_IRQ_I2C_CLAIM_ID);
    write32(I2C + 28, 3);
    write32(IC + 24, `BENCH_IRQ_I2C_CLAIM_ID);
    write32(I2C + 8, 32'h20); // COMMAND.RECOVER: nine clocks and STOP
    wait_i2c_idle();
    expect32(I2C + 28, 1);
    write32(I2C + 28, 1);
    assert (!i2c_scl_low && !i2c_sda_low) else begin
        $fatal(1, "I2C recovery did not release both pads");
    end
    write32(I2C + 20, 1000); // 10-us deadline for a stuck bus
    i2c_peer_scl_low = 1;
    write32(I2C + 8, 7);
    wait_i2c_idle();
    expect32(I2C + 28, 5); // DONE and TIMEOUT
    assert (!i2c_scl_low && !i2c_sda_low) else begin
        $fatal(1, "I2C timeout retained a drive-low request");
    end
    i2c_peer_scl_low = 0;
    expect32(IC + 24, `BENCH_IRQ_I2C_CLAIM_ID);
    write32(I2C + 28, 5);
    write32(IC + 24, `BENCH_IRQ_I2C_CLAIM_ID);
    expect32(IC, 0);
    expect32(I2C + 32, 0, 1); // first word beyond the installed bank
endtask
