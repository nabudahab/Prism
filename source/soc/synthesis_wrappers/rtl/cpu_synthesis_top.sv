`include "tile_selection.vh"
`include "memory_port_if.vh"
`include "mmio_if.vh"
`include "datapath_report_if.vh"

// CPU/fabric boundary for make synth <SoC manifest> BOUNDARY=cpu.
// clk and asynchronous active-low n_rst serve every tile and the fabric. IRQs
// broadcast to all harts; the master placeholder stays idle. The external
// memory target follows memory_port_if.vh.
module cpu_synthesis_top (
    input logic clk,
    input logic n_rst,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq,
    output logic memory_valid,
    output logic [1:0] memory_operation,
    output logic [31:0] memory_address,
    output logic [63:0] memory_write_data,
    output logic [7:0] memory_mask,
    input logic memory_complete,
    input logic memory_error,
    input logic [63:0] memory_read_data,
    output logic halted, // every hart halted and flushed
    output logic [`PRISM_NUM_HARTS * `PRISM_RETIREMENT_LANES * $bits(datapath_report_pkg::retirement_t)-1:0] retired
);
    // One hart's report: PRISM_RETIREMENT_LANES records, lane 0 in the low bits.
    localparam int REPORT_BITS = `PRISM_RETIREMENT_LANES * $bits(datapath_report_pkg::retirement_t);

    memory_port_if memory();
    mmio_if masters[1]();
    assign masters[0].clk = clk;
    assign masters[0].n_rst = n_rst;
    assign masters[0].valid = 1'b0;
    assign masters[0].write = 1'b0;
    assign masters[0].address = '0;
    assign masters[0].write_data = '0;
    assign masters[0].byte_enable = '0;

    cpu #(.NUM_HARTS(`PRISM_NUM_HARTS), .NUM_MASTERS(0)) processor (
        .clk(clk), .n_rst(n_rst), .fabric_n_rst(n_rst),
        .tile_clk({`PRISM_NUM_HARTS{clk}}), .tile_n_rst({`PRISM_NUM_HARTS{n_rst}}),
        .halt(halted), .ramif(memory), .masters(masters),
        .soft_irq({`PRISM_NUM_HARTS{soft_irq}}), .timer_irq({`PRISM_NUM_HARTS{timer_irq}}),
        .external_irq({`PRISM_NUM_HARTS{external_irq}}), .watch_fetch_address('0), .watch_fetched()
    );
    assign memory_valid = memory.valid;
    assign memory_operation = memory.operation;
    assign memory_address = memory.address;
    assign memory_write_data = memory.write_data;
    assign memory_mask = memory.byte_enable;
    assign memory.complete = memory_complete;
    assign memory.error = memory_error;
    assign memory.read_data = memory_read_data;

    // Hart h's report occupies retired[h*REPORT_BITS +: REPORT_BITS].
    for (genvar hart = 0; hart < `PRISM_NUM_HARTS; hart++) begin : observation
        assign retired[hart * REPORT_BITS +: REPORT_BITS] = processor.reports[hart].retired;
    end
endmodule
