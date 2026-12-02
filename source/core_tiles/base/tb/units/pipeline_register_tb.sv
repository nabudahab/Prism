`timescale 1ns/1ps
`include "datapath_packets_pkg.vh"

// Pipeline register with independently driven payload enable and occupancy action.
// Checks load/hold/invalidate combinations and asynchronous reset of occupancy while
// payload survives.
// Run: make sim configs/base.toml BENCH=pipeline_register_tb.sv
module pipeline_register_tb;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;
    logic clk = 0;
    logic n_rst = 0;
    logic load_enable = 0;
    always #5 clk = !clk;
    stage_action_t action = STAGE_HOLD;
    pipeline_packet_t packet_in,
    packet_out;
    pipeline_register DUT(.*);

    initial begin
        packet_in = '0;
        repeat (2) begin
            @(negedge clk);
        end

        assert (packet_out.valid === 1'b0)
        else begin
            $fatal(1, "Reset occupancy");
        end

        n_rst = 1;
        // Load an occupied packet, then change its input while payload capture is off;
        // HOLD must preserve both occupancy and the previously captured fault metadata.
        packet_in.instruction.pc = 32'h100;
        packet_in.valid = 1;
        packet_in.exception = '{valid: 1'b1, cause: 8'd4, mtval: 32'h123};
        load_enable = 1;
        action = STAGE_LOAD;
        @(negedge clk);
        assert (packet_out === packet_in)
        else begin
            $fatal(1, "Whole-packet load");
        end

        load_enable = 0;
        action = STAGE_HOLD;
        packet_in.exception.mtval = 32'h456;
        packet_in.instruction.pc = 32'h200;
        @(negedge clk);
        assert (packet_out.valid && packet_out.instruction.pc == 32'h100 && packet_out.exception.mtval == 32'h123)
        else begin
            $fatal(1, "Hold changed payload");
        end

        // Invalidate occupancy first with payload held, then with payload loading.
        // A later HOLD may capture speculative payload without making it occupied.
        action = STAGE_INVALIDATE;
        @(negedge clk);
        assert (!packet_out.valid && packet_out.instruction.pc == 32'h100 && packet_out.exception.mtval == 32'h123)
        else begin
            $fatal(1, "Invalidate without payload readiness");
        end

        load_enable = 1;
        @(negedge clk);
        assert (!packet_out.valid && packet_out.instruction.pc == 32'h200)
        else begin
            $fatal(1, "Invalidate must not gate a ready payload load");
        end

        action = STAGE_HOLD;
        packet_in.instruction.pc = 32'h300;
        @(negedge clk);
        assert (!packet_out.valid && packet_out.instruction.pc == 32'h300)
        else begin
            $fatal(1, "Speculative payload capture changed occupancy");
        end

        load_enable = 0;
        action = STAGE_LOAD;
        @(negedge clk);
        assert (packet_out.valid && packet_out.instruction.pc == 32'h300)
        else begin
            $fatal(1, "Occupancy action depends on payload load");
        end

        // After marking the saved payload occupied, assert reset asynchronously.
        // Only occupancy clears; the unreset payload remains available for comparison.
        n_rst = 0;
        #1;
        assert (!packet_out.valid && packet_out.instruction.pc == 32'h300)
        else begin
            $fatal(1, "Reset must only clear occupancy");
        end

        $display("PASS: pipeline payload load/hold and independent occupancy/reset actions");
        $finish;
    end
    initial begin
        #500;
        $fatal(1, "Pipeline-register timeout");
    end
endmodule
