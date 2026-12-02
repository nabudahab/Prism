// MMIO access tasks shared by spi_trial's frames and segments cases. Each case includes
// this file after declaring its own clk and device bus, with SPI_TRIAL_BUS defined
// as that bus's name through the case block (frames.bus, segments.bus); Verilator 5.020
// resolves an interface instance in a generate block from a task only by that path. The
// tasks drive the case's bus at spi_trial's TEST_BASE.
// Run: make sim source/soc/peripherals/spi/component.toml BENCH=spi_tb

// raw_access presents one beat after a falling clk edge and holds it through completion;
// fail is the expected error response.
task automatic raw_access(input bit wr, input logic [31:0] address,
    input logic [63:0] value, input logic [7:0] lanes, input bit fail,
    output logic [63:0] got);
    @(negedge clk);
    `SPI_TRIAL_BUS.valid = 1;
    `SPI_TRIAL_BUS.write = wr;
    `SPI_TRIAL_BUS.address = address;
    `SPI_TRIAL_BUS.write_data = value;
    `SPI_TRIAL_BUS.byte_enable = lanes;
    do begin
        @(posedge clk);
    end
    while (!`SPI_TRIAL_BUS.ready);
    assert(`SPI_TRIAL_BUS.error == fail)
    else begin
        $fatal(1, "MMIO error address=%x lanes=%x write=%0d expected=%0d", address, lanes, wr, fail);
    end
    got = `SPI_TRIAL_BUS.read_data;
    @(negedge clk);
    `SPI_TRIAL_BUS.valid = 0;
endtask

// access places a 32-bit register access in its beat half. spi.sv returns the addressed
// register in that half and zero in the other, so a nonzero unselected word fails.
task automatic access(input bit wr, input int offset, input logic [31:0] value,
    output logic [31:0] got, input logic [3:0] lanes = 4'hf, input bit fail = 0);
    logic [63:0] beat;
    raw_access(wr, (TEST_BASE + 32'(offset)) & 32'hfffffff8,
        offset[2] ? {value, 32'b0} : {32'b0, value},
        offset[2] ? {lanes, 4'b0} : {4'b0, lanes}, fail, beat);
    assert(offset[2] ? beat[31:0] == 0 : beat[63:32] == 0)
    else begin
        $fatal(1, "Read data occupies the unselected word");
    end
    got = offset[2] ? beat[63:32] : beat[31:0];
endtask
