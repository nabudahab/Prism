`timescale 1ns/1ps
`include "mmio_if.vh"
`include "memory_map_pkg.vh"

// Independent spi instances are driven directly.
// Base trials: 0 = TEST_BASE (the map default); 1 = 0x400a0040 (relocated).
// All four fixtures share a 100-MHz clock and have independent pin models.
// Stimulus checks completion, lanes, clock timing, chip select, interrupt races
// and asynchronous reset.
// frames: 8/9/10-bit DATA transfers at dividers 1, 2 and 5 with a MISO reply model.
// After a blocked DATA write completes, fields that name a CONFIG write without
// valid must change nothing.
// segments: single/quad TX, RX and dummy phases with 1-1-4 and 1-4-4 flash models,
// and register writes that meet either busy engine.
// The segment model checks driver overlap on the four data lanes. Both fixtures
// compare the DMA request levels with BUSY and RX_VALID on every edge.
// Case files beside this bench use spi_tb_<case>.svh.
// Run: make sim source/soc/peripherals/spi/component.toml BENCH=spi_tb
module spi_tb #(
    parameter logic [31:0] TEST_BASE = memory_map_pkg::SPI_BASE
);
    logic clk = 0;
    wire [1:0] done;

    always #5 begin
        clk = !clk;
    end

    for (genvar base_index = 0; base_index < 2; base_index++) begin : bases
        spi_trial #(.TEST_BASE(base_index == 0 ? TEST_BASE : 32'h400a0040)) trial (
            .clk(clk),
            .done(done[base_index])
        );
    end

    initial begin
        wait (&done);
        $display("PASS: SPI frames and QSPI segments at both bases");
        $finish;
    end
endmodule

// Independent frame and segment fixtures use the same register base.
// done requires both pin models and all MMIO checks to finish at TEST_BASE.
// Both cases include spi_trial_access.svh for their MMIO access tasks.
module spi_trial #(
    parameter logic [31:0] TEST_BASE = memory_map_pkg::SPI_BASE
) (
    input logic clk,
    output wire done
);
    import memory_map_pkg::*;

    if (1) begin : frames
        `include "spi_tb_frames.svh"
    end

    if (1) begin : segments
        `include "spi_tb_segments.svh"
    end

    assign done = frames.done && segments.done;
endmodule
