`include "coherent_bus_if.vh"
`include "core_uarch_pkg.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`include "ahb5_pkg.vh"

// Hazard3 tile with selected caches behind the native AHB phase adapters.
// clk/n_rst drive both bridges and the CPU; RESET_PC overrides the native default.
// coherent follows coherent_bus_if.vh alongside the data channel of cache_bus.
module core_tile #(
    parameter int CORE_ID=0,
    parameter logic [31:0] RESET_PC=0,
    parameter logic [31:0] HART_ID=CORE_ID
)(
    input logic clk,
    input logic n_rst,
    cache_fabric_if cache_bus,
    coherent_bus_if.cache coherent,
    datapath_report_if.producer report,
    output logic halted,
    output logic flushed,
    input tri0 soft_irq,
    input tri0 timer_irq,
    input tri0 external_irq
);
    ahb5_pkg::ahb_request_t instruction;
    ahb5_pkg::ahb_request_t data;
    ahb5_pkg::ahb_response_t instruction_response;
    ahb5_pkg::ahb_response_t data_response;
    logic fence_i_vld;
    logic fence_d_vld;
    logic fence_rdy;
    hazard3_tile #(.CORE_ID(CORE_ID),.RESET_PC(RESET_PC),.HART_ID(HART_ID)) core (
        .clk(clk),.n_rst(n_rst),.irq(core_uarch_pkg::NUM_IRQS'(external_irq)),.soft_irq(soft_irq),.timer_irq(timer_irq),
        .instruction(instruction),.data(data),.instruction_response(instruction_response),.data_response(data_response),
        .fault(),.halted(halted),.flushed(),
        .fence_i_vld(fence_i_vld), .fence_d_vld(fence_d_vld), .fence_rdy(fence_rdy)
    );
    cache_adapter #(.HOLD_CYCLES(core_uarch_pkg::EXCLUSIVE_HOLD_CYCLES)) caches (
        .clk(clk), .n_rst(n_rst), .instruction(instruction), .data(data),
        .instruction_response(instruction_response), .data_response(data_response),
        .fence_i_vld(fence_i_vld), .fence_d_vld(fence_d_vld), .fence_rdy(fence_rdy),
        .halted(halted), .flushed(flushed), .cache_bus(cache_bus), .coherent(coherent)
    );

    // This tile emits no retirement records: retirement-stream Spike
    // comparison is unavailable (docs/verification.md). Program execution
    // and final-state checks use their own completion observations.
    assign report.retired='0;
endmodule
