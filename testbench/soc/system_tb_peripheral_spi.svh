// CASE="peripheral_spi": complete SoC, blocking debug stimulus and digital
// pad models check QSPI register/decode behavior through MMIO CDC.
// Constant resolved DQ inputs check receive routing; edge monitors check TX,
// released dummy phases and held CS. Flash opcodes use the standalone model.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=peripheral_spi

typedef enum logic [1:0] {
    OBSERVE_NONE,
    OBSERVE_QUAD,
    OBSERVE_LEGACY,
    OBSERVE_RELEASED
} observation_t;
observation_t observation = OBSERVE_NONE;
int observed_edges = 0;
logic [31:0] observed_quad = 0;
logic [9:0] observed_legacy = 0;

always @(posedge spi_sck) begin
    if (observation != OBSERVE_NONE) begin
        assert (!spi_cs_n) else begin
            $fatal(1, "SPI clock edge while CS released");
        end
        observed_edges++;
        case (observation)
            OBSERVE_QUAD: begin
                assert (qspi_dq_oe == 4'hf) else begin
                    $fatal(1, "Quad TX did not drive four lanes");
                end
                observed_quad = {observed_quad[27:0], qspi_dq_out};
            end

            OBSERVE_LEGACY: begin
                assert (qspi_dq_oe == 4'h1) else begin
                    $fatal(1, "Legacy TX drive mask");
                end
                observed_legacy = {observed_legacy[8:0], qspi_dq_out[0]};
            end

            OBSERVE_RELEASED: begin
                assert (qspi_dq_oe == 0) else begin
                    $fatal(1, "Receive/dummy phase drives a DQ lane");
                end
            end

            default: begin
            end
        endcase
    end
end

task automatic wait_qspi_segment;
    logic [31:0] status;
    status = 1;
    for (int poll = 0; poll < 100 && status[0]; poll++) begin
        read32(`BENCH_SPI_BASE + 32'h34, status); // SEGMENT_STATUS.BUSY
    end
    assert (status == 2) else begin
        $fatal(1, "Segment failed to publish COMPLETE");
    end
endtask

task automatic run_scenario;
    localparam logic [31:0] SPI = `BENCH_SPI_BASE;
    localparam logic [31:0] IC = `BENCH_IRQ_BASE;
    expect32(SPI + 32'h38, 15); // four implemented CAPABILITIES bits
    write32(SPI + 8, 8); // DIVIDER: 6.25-MHz SCK at 100-MHz bus
    write32(SPI + 12, 1); // CS_HOLD
    write32(SPI + 16, 2); // IRQ_ENABLE.SEGMENT_COMPLETE
    write32(IC + 4, `BENCH_IRQ_SPI_MASK);
    qspi_dq_in = 4'ha;
    write32(SPI + 32'h20, 3); // QUAD, DIRECTION=RX
    write32(SPI + 32'h24, 8); // eight nibbles fill the receive word
    observation = OBSERVE_RELEASED;
    observed_edges = 0;
    write32(SPI + 32'h30, 1); // SEGMENT_COMMAND.START
    wait_qspi_segment();
    expect32(IC, `BENCH_IRQ_SPI_MASK);
    assert (system_tb.peripheral_spi.dut.core_external_irq && observed_edges == 8) else begin
        $fatal(1, "Quad receive edges or CPU-domain IRQ");
    end
    expect32(IC + 24, `BENCH_IRQ_SPI_CLAIM_ID);
    expect32(SPI + 32'h2c, 32'haaaaaaaa); // SEGMENT_RX; consumes completion
    observation = OBSERVE_NONE;
    write32(IC + 24, `BENCH_IRQ_SPI_CLAIM_ID);

    write32(SPI + 32'h20, 1); // QUAD, DIRECTION=TX
    write32(SPI + 32'h28, 32'h1234abcd);
    observed_edges = 0;
    observed_quad = 0;
    observation = OBSERVE_QUAD;
    write32(SPI + 32'h30, 1);
    expect32(SPI + 32'h2c, 0); // blocks until TX completion
    observation = OBSERVE_NONE;
    assert (observed_edges == 8 && observed_quad == 32'h1234abcd && !spi_cs_n) else begin
        $fatal(1, "Quad TX payload, count or CS retention");
    end

    write32(SPI + 32'h20, 4); // single-lane dummy clocks
    write32(SPI + 32'h24, 7);
    observed_edges = 0;
    observation = OBSERVE_RELEASED;
    write32(SPI + 32'h30, 1);
    expect32(SPI + 32'h2c, 0);
    observation = OBSERVE_NONE;
    assert (observed_edges == 7) else begin
        $fatal(1, "Dummy cycle count");
    end

    write32(SPI + 32'h20, 2); // single-lane RX samples DQ1
    write32(SPI + 32'h24, 8);
    qspi_dq_in = 4'h2;
    write32(SPI + 32'h30, 1);
    expect32(SPI + 32'h2c, 255);
    write32(SPI + 24, 9); // legacy CONFIG.FRAME_BITS
    observed_edges = 0;
    observed_legacy = 0;
    observation = OBSERVE_LEGACY;
    write32(SPI, 32'h141); // nine-bit legacy DATA
    expect32(SPI, 0); // legacy MISO is tied low independently of DQ1
    observation = OBSERVE_NONE;
    assert (observed_edges == 9 && observed_legacy == 10'h141) else begin
        $fatal(1, "Legacy frame behavior through complete SoC");
    end
    expect32(SPI + 32'h1c, 0, 1); // reserved legacy hole
    expect32(SPI + 32'h3c, 0, 1); // beyond the installed register extent
    write32(SPI + 12, 0);
    assert (spi_cs_n && qspi_dq_oe == 0) else begin
        $fatal(1, "Idle SPI pad ownership");
    end
endtask
