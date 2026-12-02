`timescale 1ns/1ps
`include "icache_if.vh"
`include "dcache_if.vh"
`include "datapath_report_if.vh"

// Singlecycle datapath with a delayed-memory program harness and independent directed
// fixtures. Each directed fixture drives its own 10 ns clock and active-low reset.
// PROGRAM selects the RAM-image harness. Directed case files beside this bench use
// datapath_tb_<case>.svh. They cover atomics, compressed_execution, fence, memory_rate,
// retirement_counter_order, traps.
// Run: make sim verification/configs/singlecycle.toml BENCH=datapath_tb CASE=directed
module datapath_tb #(parameter bit PROGRAM = 0);
    if (PROGRAM) begin : program_case
        `include "datapath_tb_program.svh"
    end
    else begin : directed
        if (1) begin : traps
            `include "datapath_tb_traps.svh"
        end

        if (1) begin : memory_rate
            `include "datapath_tb_memory_rate.svh"
        end

        if (1) begin : retirement_counter_order
            `include "datapath_tb_retirement_counter_order.svh"
        end

        if (1) begin : atomics
            `include "datapath_tb_atomics.svh"
        end

        if (1) begin : compressed_execution
            `include "datapath_tb_compressed_execution.svh"
        end

        if (1) begin : fence
            `include "datapath_tb_fence.svh"
        end

        initial begin
            wait (traps.done && memory_rate.done && retirement_counter_order.done && atomics.done &&
                compressed_execution.done && fence.done);
            $display("PASS datapath_tb: all directed cases");
            $finish;
        end
    end
endmodule
