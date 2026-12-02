// CASE="peripheral_pwm": complete SoC, blocking debug stimulus and digital
// pad models check PWM register/decode behavior through MMIO CDC.
// PWM checks decoder separation from installed GPIO banks, channel 31 and wrap IRQ through CDC.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=peripheral_pwm

if (1) begin : pwm_registers
    task automatic check_registers;
        access_limit = 100;
        if (`BENCH_HAS_GPIO_A) begin
            write32(`BENCH_GPIO_A_BASE + 4, 32'h5a);
            expect32(`BENCH_GPIO_A_BASE + 4, 32'h5a);
        end
        if (`BENCH_HAS_GPIO_B) begin
            write32(`BENCH_GPIO_B_BASE + 4, 32'ha5);
            expect32(`BENCH_GPIO_B_BASE + 4, 32'ha5);
        end
        expect32(`BENCH_PWM_BASE + 32'h80, 0, 1);
        // Timer 3's four-tick period and duty hold channel 31 high; bit 3 enables its wrap IRQ.
        write32(`BENCH_PWM_BASE + 32'h2c, 4);
        write32(`BENCH_PWM_BASE + 32'h7c, 4);
        write32(`BENCH_PWM_BASE + 12, 8);
        write32(`BENCH_PWM_BASE, 32'h80000000);
        write32(`BENCH_PWM_BASE + 24, 8);
        write32(`BENCH_IRQ_BASE + 12, `BENCH_IRQ_PWM_MASK);
        write32(`BENCH_PWM_BASE + 8, 8);
        expect32(`BENCH_PWM_BASE + 20, 32'h80000000);
        expect32(`BENCH_IRQ_BASE, `BENCH_IRQ_PWM_MASK);
        assert (system_tb.peripheral_pwm.dut.core_external_irq && pwm_out == 32'h80000000 && pwm_oe == 32'h80000000) else begin
            $fatal(1, "PWM bit31/IRQ crossing");
        end
        expect32(`BENCH_IRQ_BASE + 24, `BENCH_IRQ_PWM_CLAIM_ID);
        write32(`BENCH_PWM_BASE + 8, 0);
        write32(`BENCH_PWM_BASE + 28, 8);
        write32(`BENCH_IRQ_BASE + 24, `BENCH_IRQ_PWM_CLAIM_ID);
        expect32(`BENCH_IRQ_BASE, 0);
        assert (!system_tb.peripheral_pwm.dut.core_external_irq) else begin
            $fatal(1, "PWM IRQ clear crossing");
        end
        $display("PASS: PWM/GPIO map, bit31 and wrap IRQ through production CDC");
        access_limit = 1000;
    endtask
end

task automatic run_scenario;
    system_tb.peripheral_pwm.pwm_registers.check_registers();
endtask
