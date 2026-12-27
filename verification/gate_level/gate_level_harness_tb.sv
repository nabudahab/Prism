`timescale 1ns/1ps

// gate_level_harness, the shared GLS clock/reset/trace module, with direct-reset
// and delayed-reset counters. A 50-ns transport delay models reset routing
// longer than either tested clock period. Checks that the loader can clock
// RAM during reset and both clocks wait for reset distribution on release.
// The low observed bit stands for the retirement records; +RECORD sets it.
// Run: PYTHONPATH=.:verification python3 -m unittest tests.test_gate_level.ResetTests
module gate_level_harness_tb;
    logic clk;
    logic peripheral_clk;
    logic n_rst;
    logic delayed_n_rst;
    logic window_done;
    logic load_ready;
    bit load_done;
    logic [3:0] reference_count;
    logic [3:0] delayed_count;
    bit record;

    initial record = $test$plusargs("RECORD");

    gate_level_harness #(.WIDTH(2), .RETIRED_W(1), .LOAD_IMAGE(1)) harness (
        .clk(clk),
        .peripheral_clk(peripheral_clk),
        .n_rst(n_rst),
        .observed({1'b1, record}),
        .halted(1'b0),
        .load_done(load_done),
        .load_ready(load_ready),
        .window_done(window_done)
    );

    initial begin
        wait (load_ready);
        repeat (24) begin
            @(negedge clk);
            if (n_rst !== 1'b0) begin
                $fatal(1, "CPU reset released while the loader was active");
            end
        end
        load_done = 1'b1;
    end

    gate_level_delay reset_route (
        .delay_ns(50.0), // two and a half 20-ns CPU periods
        .d(n_rst),
        .q(delayed_n_rst)
    );

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            reference_count <= '0;
        end
        else begin
            reference_count <= reference_count + 1'b1;
        end
    end

    always_ff @(posedge clk or negedge delayed_n_rst) begin
        if (!delayed_n_rst) begin
            delayed_count <= '0;
        end
        else begin
            delayed_count <= delayed_count + 1'b1;
        end
    end

    always @(posedge clk or posedge peripheral_clk) begin
        if (n_rst && delayed_n_rst !== 1'b1) begin
            $fatal(1, "Clock starts before routed reset settles");
        end
    end

    always @(posedge clk) begin
        if (n_rst && reference_count !== delayed_count) begin
            $fatal(1, "Reset distribution changes the first execution edge");
        end
    end

    always @(posedge window_done) begin
        $display("PASS: routed reset settles before both clocks restart");
        $finish;
    end
endmodule
