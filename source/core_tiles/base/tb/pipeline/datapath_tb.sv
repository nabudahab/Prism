`timescale 1ns/1ps
`include "icache_if.vh"
`include "dcache_if.vh"
`include "datapath_packets_pkg.vh"
`include "datapath_report_pkg.vh"

// Base datapath with a delayed-memory program harness and independent directed fixtures.
// Each directed fixture drives its own 10 ns clock and active-low reset.
// PROGRAM selects the RAM-image harness. Directed case files beside this bench use
// datapath_tb_<case>.svh. They cover address_alignment, base_interrupt, branch_exception,
// branch_fault_defer, compressed_execution, control_flow_cancel, divide_pipeline, exception_pipeline,
// fetch_fault, interrupt_order, mret_pipeline, mtvec_pipeline, multiply_pipeline,
// mwberr_decode_race, retirement_counter_order, trap_ack, trap_csr_order, wfi.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed
module datapath_tb #(
    parameter bit PROGRAM = 0,
    parameter logic [25:0] EXTENSIONS = core_uarch_pkg::ISA_EXTENSIONS
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;

    if (PROGRAM) begin : program_case
        `include "datapath_tb_program.svh"
    end
    else begin : directed
        if (1) begin : address_alignment
            `include "datapath_tb_address_alignment.svh"
        end

        if (1) begin : base_interrupt
            `include "datapath_tb_base_interrupt.svh"
        end

        if (1) begin : branch_exception
            `include "datapath_tb_branch_exception.svh"
        end

        if (1) begin : branch_fault_defer
            `include "datapath_tb_branch_fault_defer.svh"
        end

        for (genvar case_index = 0; case_index < 4; case_index++) begin : control_flow_cancel
            `include "datapath_tb_control_flow_cancel.svh"
        end

        if (1) begin : compressed_execution
            `include "datapath_tb_compressed_execution.svh"
        end

        for (genvar case_index = 0; case_index < 2; case_index++) begin : divide_pipeline
            `include "datapath_tb_divide_pipeline.svh"
        end

        if (1) begin : exception_pipeline
            `include "datapath_tb_exception_pipeline.svh"
        end

        for (genvar case_index = 0; case_index < 2; case_index++) begin : fetch_fault
            `include "datapath_tb_fetch_fault.svh"
        end

        if (1) begin : interrupt_order
            `include "datapath_tb_interrupt_order.svh"
        end

        for (genvar case_index = 0; case_index < 6; case_index++) begin : mret_pipeline
            `include "datapath_tb_mret_pipeline.svh"
        end

        if (1) begin : mtvec_pipeline
            `include "datapath_tb_mtvec_pipeline.svh"
        end

        for (genvar case_index = 0; case_index < 2; case_index++) begin : multiply_pipeline
            `include "datapath_tb_multiply_pipeline.svh"
        end

        if (1) begin : mwberr_decode_race
            `include "datapath_tb_mwberr_decode_race.svh"
        end

        if (1) begin : retirement_counter_order
            `include "datapath_tb_retirement_counter_order.svh"
        end

        for (genvar case_index = 0; case_index < 21; case_index++) begin : trap_ack
            `include "datapath_tb_trap_ack.svh"
        end

        for (genvar case_index = 0; case_index < 4; case_index++) begin : trap_csr_order
            `include "datapath_tb_trap_csr_order.svh"
        end

        if (1) begin : wfi
            `include "datapath_tb_wfi.svh"
        end

        initial begin
            wait (address_alignment.done);
            wait (base_interrupt.done);
            wait (branch_exception.done);
            wait (branch_fault_defer.done);
            wait (compressed_execution.done);
            wait (control_flow_cancel[0].done);
            wait (control_flow_cancel[1].done);
            wait (control_flow_cancel[2].done);
            wait (control_flow_cancel[3].done);
            wait (divide_pipeline[0].done);
            wait (divide_pipeline[1].done);
            wait (exception_pipeline.done);
            wait (fetch_fault[0].done);
            wait (fetch_fault[1].done);
            wait (interrupt_order.done);
            wait (mret_pipeline[0].done);
            wait (mret_pipeline[1].done);
            wait (mret_pipeline[2].done);
            wait (mret_pipeline[3].done);
            wait (mret_pipeline[4].done);
            wait (mret_pipeline[5].done);
            wait (mtvec_pipeline.done);
            wait (multiply_pipeline[0].done);
            wait (multiply_pipeline[1].done);
            wait (mwberr_decode_race.done);
            wait (retirement_counter_order.done);
            wait (trap_ack[0].done);
            wait (trap_ack[1].done);
            wait (trap_ack[2].done);
            wait (trap_ack[3].done);
            wait (trap_ack[4].done);
            wait (trap_ack[5].done);
            wait (trap_ack[6].done);
            wait (trap_ack[7].done);
            wait (trap_ack[8].done);
            wait (trap_ack[9].done);
            wait (trap_ack[10].done);
            wait (trap_ack[11].done);
            wait (trap_ack[12].done);
            wait (trap_ack[13].done);
            wait (trap_ack[14].done);
            wait (trap_ack[15].done);
            wait (trap_ack[16].done);
            wait (trap_ack[17].done);
            wait (trap_ack[18].done);
            wait (trap_ack[19].done);
            wait (trap_ack[20].done);
            wait (trap_csr_order[0].done);
            wait (trap_csr_order[1].done);
            wait (trap_csr_order[2].done);
            wait (trap_csr_order[3].done);
            wait (wfi.done);
            $display("PASS: datapath_tb: every directed case");
            $finish;
        end
    end
endmodule
