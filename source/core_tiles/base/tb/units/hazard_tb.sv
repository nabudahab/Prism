`timescale 1ns/1ps
`include "hazard_if.vh"

// Combinational hazard unit with explicit decode operands and EX-load producer.
// Checks the load-use interlock, independent operands and x0 exclusion.
// Run: make sim configs/base.toml BENCH=hazard_tb.sv
module hazard_tb;
    import riscv_pkg::*;
    import datapath_packets_pkg::*;
    hazard_if hif();
    hazard DUT(hif);
    decode_hazard_t consumer;
    load_hazard_t producer;
    assign hif.decode_request = consumer;
    assign hif.execute_request = producer;

    task automatic expect_stall(input logic expected);
        #1;
        assert (hif.interlock == expected)
        else begin
            $fatal(1, "Incorrect scalar load-use interlock");
        end
    endtask
    initial begin
        // Move one pending EX load across both decode source indices and an unrelated
        // destination. Only a nonzero, still-pending dependency requests a bubble.
        consumer = '{rs1: 5'd7, rs2: 5'd9};
        producer = '0;
        expect_stall(0);
        producer = '{destination: 5'd7, pending: 1'b1};
        expect_stall(1); // EX load feeds rs1.
        producer.destination = 9;
        expect_stall(1); // EX load feeds rs2.
        producer.destination = 10;
        expect_stall(0); // Independent instruction.
        producer.destination = 0;
        consumer = '0;
        expect_stall(0); // x0 never creates a dependency.
        consumer.rs1 = 7;
        producer = '{destination: 5'd7, pending: 1'b0};
        expect_stall(0); // An ALU result will be forwarded from MEM.
        producer = '0;
        expect_stall(0); // A completed load has left EX; MEM backpressure is separate.
        $display("PASS: scalar EX load-use dependencies, independent operands, ALU forwarding and x0");
        $finish;
    end
endmodule
