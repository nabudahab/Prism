`include "memory_map_pkg.vh"
`include "datapath_report_if.vh"

// Flat serv_hart boundary for make synth BOUNDARY=core. The instruction and data
// channels, described in serv_hart.sv, pass through without added latency.
module core_synthesis_top (
    input logic clk,
    input logic n_rst,
    output logic instruction_read,
    output logic [31:0] instruction_address,
    input logic instruction_ready,
    input logic instruction_error,
    input logic [31:0] instruction_data,
    output logic data_read,
    output logic data_write,
    output logic data_fence,
    output logic data_fence_i,
    output logic [31:0] data_address,
    output logic [3:0] data_select,
    output logic [31:0] data_write_data,
    input logic data_ready,
    input logic data_error,
    input logic [31:0] data_read_data,
    input logic writeback_failed,
    input logic [31:0] writeback_failed_line,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq,
    output logic halted,
    output logic [$bits(datapath_report_pkg::retirement_t)-1:0] retired
);
    datapath_report_if #(.LANES(1)) report();
    serv_hart #(.RESET_PC(memory_map_pkg::RAM_BASE)) core (
        .clk(clk), .n_rst(n_rst),
        .instruction_read(instruction_read), .instruction_address(instruction_address),
        .instruction_ready(instruction_ready), .instruction_error(instruction_error),
        .instruction_data(instruction_data),
        .data_read(data_read), .data_write(data_write), .data_fence(data_fence), .data_fence_i(data_fence_i),
        .data_address(data_address), .data_select(data_select), .data_write_data(data_write_data),
        .data_ready(data_ready), .data_error(data_error), .data_read_data(data_read_data),
        .writeback_failed(writeback_failed), .writeback_failed_line(writeback_failed_line), .report(report),
        .soft_irq(soft_irq), .timer_irq(timer_irq), .external_irq(external_irq), .halted(halted)
    );
    assign retired = report.retired;
endmodule
