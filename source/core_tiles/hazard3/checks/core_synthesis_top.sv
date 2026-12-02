`include "memory_map_pkg.vh"
`include "ahb5_pkg.vh"
`include "core_uarch_pkg.vh"

// Flat native AHB boundary for make synth verification/configs/hazard3.toml BOUNDARY=core and the
// core gate-level bench; clk/n_rst and AHB phase timing pass through.
module core_synthesis_top (
    input logic clk,
    input logic n_rst,
    input logic [core_uarch_pkg::NUM_IRQS-1:0] irq,
    input logic soft_irq,
    input logic timer_irq,
    output logic [$bits(ahb5_pkg::ahb_request_t)-1:0] instruction,
    output logic [$bits(ahb5_pkg::ahb_request_t)-1:0] data,
    input logic [$bits(ahb5_pkg::ahb_response_t)-1:0] instruction_response,
    input logic [$bits(ahb5_pkg::ahb_response_t)-1:0] data_response,
    output logic fence_i_vld,
    output logic fence_d_vld,
    input logic fence_rdy,
    output logic fault,
    output logic halted,
    output logic flushed
);
    hazard3_tile #(.RESET_PC(memory_map_pkg::RAM_BASE)) core(.clk(clk), .n_rst(n_rst), .irq(irq),
        .soft_irq(soft_irq), .timer_irq(timer_irq),
        .instruction(instruction), .data(data),
        .instruction_response(instruction_response), .data_response(data_response),
        .fence_i_vld(fence_i_vld), .fence_d_vld(fence_d_vld), .fence_rdy(fence_rdy),
        .fault(fault), .halted(halted), .flushed(flushed));
endmodule
