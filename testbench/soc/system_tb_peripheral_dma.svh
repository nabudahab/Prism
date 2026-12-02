// CASE="peripheral_dma": complete SoC, blocking debug stimulus and digital
// pad models check DMA register/decode behavior through MMIO CDC.
// The debug host owns the system bus: COUNT=0 exercises completion and IRQ
// claims without master beats. The ROM workload covers data movement. Channel 1
// checks a refused start and independent W1C flags through the same MMIO CDC.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=peripheral_dma

task automatic run_scenario;
    localparam logic [31:0] DMA_BASE = `BENCH_DMA_BASE;
    localparam logic [31:0] IRQ_BASE = `BENCH_IRQ_BASE;
    localparam logic [31:0] SOURCE_RAM = `PRISM_RAM_BASE;
    localparam logic [31:0] DESTINATION_RAM = `PRISM_RAM_BASE + 32'h100;
    write32(SOURCE_RAM, 32'h12345678);
    write32(DESTINATION_RAM, 32'hdeadbeef);
    expect32(DMA_BASE + 32'h10, 0);
    expect32(DMA_BASE + 32'h30, 0);
    write32(DMA_BASE, SOURCE_RAM);
    write32(DMA_BASE + 32'h04, DESTINATION_RAM);
    write32(DMA_BASE + 32'h08, 0); // Zero units complete without a memory beat.
    write32(DMA_BASE + 32'h40, 1); // IRQ_ENABLE.CHANNEL[0].
    write32(IRQ_BASE + 32'h04, `BENCH_IRQ_DMA_MASK);
    // CHANNEL0_CONTROL: ENABLE, SIZE=2, SOURCE_INCREMENT, DESTINATION_INCREMENT.
    write32(DMA_BASE + 32'h0c, 32'h1d);
    expect32(DMA_BASE + 32'h10, 2);
    expect32(DMA_BASE, SOURCE_RAM);
    expect32(DMA_BASE + 32'h04, DESTINATION_RAM);
    expect32(DMA_BASE + 32'h08, 0);
    expect32(DMA_BASE + 32'h44, 1);
    expect32(SOURCE_RAM, 32'h12345678);
    expect32(DESTINATION_RAM, 32'hdeadbeef);
    expect32(IRQ_BASE, `BENCH_IRQ_DMA_MASK);
    assert (system_tb.peripheral_dma.dut.core_external_irq)
    else begin
        $fatal(1, "DMA IRQ failed to reach the CPU domain");
    end
    expect32(IRQ_BASE + 32'h18, `BENCH_IRQ_DMA_CLAIM_ID);
    write32(DMA_BASE + 32'h10, 2); // CHANNEL0_STATUS.DONE is W1C.
    write32(IRQ_BASE + 32'h18, `BENCH_IRQ_DMA_CLAIM_ID);
    expect32(DMA_BASE + 32'h44, 0);
    expect32(IRQ_BASE, 0);
    expect32(DMA_BASE + 32'h08, 0);

    // Channel 1 rejects a word unit at an odd address and keeps its count.
    write32(DMA_BASE + 32'h20, SOURCE_RAM + 1);
    write32(DMA_BASE + 32'h24, DESTINATION_RAM);
    write32(DMA_BASE + 32'h28, 1);
    write32(DMA_BASE + 32'h2c, 5); // ENABLE and SIZE=2.
    expect32(DMA_BASE + 32'h30, 16);
    expect32(DMA_BASE + 32'h28, 1);
    expect32(DMA_BASE + 32'h44, 2);
    write32(DMA_BASE + 32'h30, 16); // CHANNEL1_STATUS.CONFIGURATION_ERROR is W1C.
    expect32(DMA_BASE + 32'h30, 0);
    expect32(DMA_BASE + 32'h44, 0);
    expect32(DMA_BASE + 32'h14, 0, 1); // Hole between channel register blocks.
    expect32(DMA_BASE + 32'h48, 0, 1); // First address past the decoded registers.
    assert (!system_tb.peripheral_dma.dut.core_external_irq)
    else begin
        $fatal(1, "DMA IRQ remained active after source and controller completion");
    end
endtask
