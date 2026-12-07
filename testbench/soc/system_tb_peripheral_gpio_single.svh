// CASE="peripheral_gpio_single": one mapped GPIO bank with resolved digital pads in
// a debug-owned SoC checks input, output, direction, SET/CLEAR/TOGGLE, IRQ_ENABLE,
// register side effects, access errors and RAM routing.
// Run: make sim configs/base.toml BENCH=system_tb CASE=peripheral_gpio_single

task automatic run_gpio_single;
    assert ({value_a, enable_a} === 0) else begin
        $fatal(1, "GPIO reset output/enable");
    end
    expect32(`BENCH_GPIO_A_BASE, 32'ha6);
    write32(`BENCH_GPIO_A_BASE + 4, 32'h35);
    write32(`BENCH_GPIO_A_BASE + 8, 32'hff);
    assert (value_a == 8'h35 && enable_a == 8'hff) else begin
        $fatal(1, "GPIO output/enable");
    end
    write32(`BENCH_GPIO_A_BASE + 12, 32'h80);
    write32(`BENCH_GPIO_A_BASE + 16, 32'h05);
    write32(`BENCH_GPIO_A_BASE + 20, 32'h30);
    expect32(`BENCH_GPIO_A_BASE + 4, 32'h80);
    write32(`BENCH_GPIO_A_BASE, 0, 1);
    expect32(`BENCH_GPIO_A_BASE + 24, 0);
    write32(`BENCH_GPIO_A_BASE + 24, 32'h5a);
    expect32(`BENCH_GPIO_A_BASE + 24, 32'h5a);
    expect32(`BENCH_GPIO_A_BASE + 36, 0);
    expect32(`BENCH_GPIO_A_BASE + 40, 0, 1);
    write32(`PRISM_RAM_BASE, 32'h12345678);
    expect32(`PRISM_RAM_BASE, 32'h12345678);
endtask
