// CASE="peripheral_adc": complete SoC, blocking debug stimulus and digital
// pad models check ADC register/decode behavior through MMIO CDC.
// Digital tagged samples enter the production ADC slot. These stimuli check
// the SoC transport and IRQ path; hard-XADC conversion has separate tests.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=peripheral_adc

task automatic offer_sample(input logic [4:0] tag, input logic [15:0] value);
    @(negedge peripheral_clk);
    adc_sample = value;
    adc_sample_channel = tag;
    adc_sample_valid = 1;
    @(negedge peripheral_clk);
    adc_sample_valid = 0;
endtask

task automatic run_scenario;
    localparam logic [31:0] ADC = `BENCH_ADC_BASE;
    localparam logic [31:0] IC = `BENCH_IRQ_BASE;
    expect32(ADC + 12, 0); // empty SAMPLE completes immediately
    write32(ADC + 4, 16); // CHANNEL.SELECT: VAUX0
    write32(ADC + 16, 3); // IRQ_ENABLE: sample and overrun
    write32(IC + 4, `BENCH_IRQ_ADC_MASK);
    write32(ADC, 1); // CONTROL.ENABLE
    assert (adc_enable && adc_channel_select == 16) else begin
        $fatal(1, "ADC controls failed to reach the sample producer");
    end
    offer_sample(3, 16'h1110); // dedicated VP/VN tag differs from selected VAUX0
    expect32(ADC + 8, 4); // STATUS.ENABLED only
    offer_sample(16, 16'ha5a0);
    expect32(ADC + 8, 5); // STATUS.ENABLED and SAMPLE_VALID
    expect32(IC, `BENCH_IRQ_ADC_MASK);
    assert (system_tb.peripheral_adc.dut.core_external_irq) else begin
        $fatal(1, "ADC sample IRQ failed to reach the CPU domain");
    end
    expect32(IC + 24, `BENCH_IRQ_ADC_CLAIM_ID);
    expect32(ADC + 12, 32'h8010a5a0); // VALID, channel 16, sample data
    write32(IC + 24, `BENCH_IRQ_ADC_CLAIM_ID);
    expect32(ADC + 12, 0);
    offer_sample(16, 16'h1230);
    offer_sample(16, 16'h4560);
    expect32(ADC + 8, 7); // enabled, valid and overrun
    expect32(ADC + 12, 32'h80101230); // unread sample survives overflow
    expect32(ADC + 20, 2); // IRQ_PENDING.OVERRUN survives consumption
    write32(ADC + 20, 2);
    expect32(IC, 0);
    write32(ADC + 4, 31, 1); // unsupported CHANNEL write must error
    expect32(ADC + 4, 16);
    write32(ADC, 0);
    expect32(ADC + 8, 0);
    expect32(ADC + 24, 0, 1); // first word beyond the installed bank
endtask
