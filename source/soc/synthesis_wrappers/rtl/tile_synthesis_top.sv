`include "memory_map_pkg.vh"
`include "tile_selection.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "datapath_report_if.vh"

// Scalar tile/cache boundary for make synth <SoC manifest> BOUNDARY=tile and gate-level comparison.
// clk/n_rst serve the tile; memory responses follow cache_fabric_if.vh.
// retired carries PRISM_RETIREMENT_LANES records, lane 0 in the low bits.
module tile_synthesis_top (
    input logic clk,
    input logic n_rst,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq,
    output logic instruction_read,
    output logic [31:0] instruction_address,
    input logic instruction_wait,
    input logic instruction_error,
    input logic [63:0] instruction_data,
    output logic data_read,
    output logic data_write,
    output logic [31:0] data_address,
    output logic [63:0] data_write_data,
    output logic [7:0] data_mask,
    input logic data_wait,
    input logic data_error,
    input logic [63:0] data_read_data,
    output logic halted,
    output logic flushed,
    output logic [`PRISM_RETIREMENT_LANES * $bits(datapath_report_pkg::retirement_t)-1:0] retired
);
    cache_fabric_if memory();
    coherent_bus_if coherent();
    assign coherent.shared = 1'b0;
    assign coherent.upgrade_wait = 1'b0;
    assign coherent.lock_wait = 1'b0;
    assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
    assign coherent.snoop_address = '0;
    datapath_report_if #(.LANES(`PRISM_RETIREMENT_LANES)) report();
    `PRISM_TILE_MODULE #(.CORE_ID(0), .RESET_PC(memory_map_pkg::RAM_BASE) `PRISM_TILE_ISA_ARG) tile (
        .clk(clk), .n_rst(n_rst),
        .soft_irq(soft_irq), .timer_irq(timer_irq), .external_irq(external_irq),
        .cache_bus(memory), .coherent(coherent), .report(report), .halted(halted), .flushed(flushed)
    );
    assign instruction_read = memory.instruction_read;
    assign instruction_address = memory.instruction_address;
    assign memory.instruction_wait = instruction_wait;
    assign memory.instruction_error = instruction_error;
    assign memory.instruction_data = instruction_data;
    assign data_read = memory.data_read;
    assign data_write = memory.data_write;
    assign data_address = memory.data_address;
    assign data_write_data = memory.data_write_data;
    assign data_mask = memory.data_mask;
    assign memory.data_wait = data_wait;
    assign memory.data_error = data_error;
    assign memory.data_read_data = data_read_data;
    assign retired = report.retired;
endmodule
