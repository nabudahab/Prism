// CASE="peripheral_gpio": complete SoC, blocking debug stimulus and digital
// pad models check GPIO register/decode behavior through MMIO CDC.
// Two GPIO banks: independent registers, pad resolution, invalid accesses and reset through CDC.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=peripheral_gpio

if (1) begin : gpio_registers
    task automatic check_registers;
        access_limit = 100;
        repeat (4) begin
            @(negedge clk);
        end
        assert ({value_a, enable_a, value_b, enable_b} === 0) else begin
            $fatal(1, "GPIO reset banks");
        end
        // INPUT (+0) samples external levels on disabled pins and loopback on enabled pins.
        // OUTPUT/+4, OUTPUT_ENABLE/+8 and SET/CLEAR/TOGGLE/+12/+16/+20 act per bank.
        expect32(`BENCH_GPIO_A_BASE, 'ha6);
        expect32(`BENCH_GPIO_B_BASE, 'h59);
        write32(`BENCH_GPIO_A_BASE + 4, 'h35);
        write32(`BENCH_GPIO_B_BASE + 4, 'hca);
        write32(`BENCH_GPIO_A_BASE + 8, 'h0f);
        write32(`BENCH_GPIO_B_BASE + 8, 'hf0);
        // Opposite enable nibbles resolve A to 0xa5 and B to 0xc9 at the pads.
        expect32(`BENCH_GPIO_A_BASE, 'ha5);
        expect32(`BENCH_GPIO_B_BASE, 'hc9);
        write32(`BENCH_GPIO_A_BASE + 12, 'h80);
        write32(`BENCH_GPIO_B_BASE + 16, 'h08);
        write32(`BENCH_GPIO_A_BASE + 20, 'h30);
        write32(`BENCH_GPIO_B_BASE + 20, 'h80);
        expect32(`BENCH_GPIO_A_BASE + 4, 'h85);
        expect32(`BENCH_GPIO_B_BASE + 4, 'h42);
        write32(`BENCH_GPIO_A_BASE + 8, 0);
        write32(`BENCH_GPIO_B_BASE + 8, 0);
        expect32(`BENCH_GPIO_A_BASE, 'ha6);
        expect32(`BENCH_GPIO_B_BASE, 'h59);
        write32(`BENCH_GPIO_B_BASE, 0, 1);
        expect32(`BENCH_GPIO_B_BASE + 40, 0, 1);
        expect32(`BENCH_GPIO_A_BASE + 64, 0, 1);
        expect32(`BENCH_GPIO_B_BASE + 4, 'h42);
        $display("PASS: independent GPIO registers, live inputs, released inputs, aliases and errors across CDC");

        @(negedge clk);
        n_rst = 0;
        debug_control = 0;
        repeat (4) begin
            @(negedge clk);
        end
        assert ({value_a, enable_a, value_b, enable_b} === 0) else begin
            $fatal(1, "GPIO reset after register checks");
        end
        debug_control = 1;
        n_rst = 1;
        access_limit = 1000;
    endtask
end

task automatic run_scenario;
    system_tb.peripheral_gpio.gpio_registers.check_registers();
endtask
