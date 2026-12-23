`timescale 1ns/1ps

// Generated Nexys Video prism_system_fpga with UNISIM clocks and a tracked
// prism_system observation model, which drives the sampled switches and their
// complement with reset-gated half-bank enables. Checks clock period/duty, reset release
// on a locked clock edge, asynchronous pad isolation and sampled input routing.
// Trial raw: the CPU and the peripherals share one domain on the 100-MHz input.
// Trial six: 8/9/40/50/127/128-ns CPU clocks and a 10-ns peripheral clock.
// CLOCK_COUNT matches the domain observations in the generated bindings.
// Run: make sim source/platform/nexys_video/platform.toml
module prism_system_fpga_tb #(parameter int CLOCK_COUNT = 3);
    logic CLK_100MHZ = 0;
    logic CPU_RESETN = 0;
    logic [7:0] sw = 8'ha6;
    tri [7:0] ja;
    tri [7:0] jb;
    wire [CLOCK_COUNT-1:0] clocks;
    wire [CLOCK_COUNT-1:0] resets;
    always #5 CLK_100MHZ = ~CLK_100MHZ;
    prism_system_fpga dut(.*);
    `include "prism_system_board_bindings.svh"

    for (genvar domain = 0; domain < CLOCK_COUNT; domain++) begin : clock_checks
        always @(posedge resets[domain]) begin
            if (clocks[domain] !== 1 || !dut.locked || !CPU_RESETN) begin
                $fatal(1, "Domain %0d reset release off clock/lock", domain);
            end
        end
    end

    initial begin
        #100;
        if (ja !== 8'bzzzzzzzz || jb !== 8'bzzzzzzzz) begin
            $fatal(1, "Pads drive during reset");
        end
        CPU_RESETN = 1;
        wait (&resets);
        repeat (6) begin
            @(negedge CLK_100MHZ);
        end
        if (dut.io_shared !== sw || ja !== 8'bzzzz0110 || jb !== 8'b0101zzzz) begin
            $fatal(1, "Shared sample/output-enable routing: %x %b %b", dut.io_shared, ja, jb);
        end
        sw = 8'h3c;
        @(negedge CLK_100MHZ);
        #0.001;
        if (dut.io_shared === sw) begin
            $fatal(1, "Shared sampler skips synchronization stages");
        end
        repeat (4) begin
            @(negedge CLK_100MHZ);
        end
        if (dut.io_shared !== sw || ja !== 8'bzzzz1100 || jb !== 8'b1100zzzz) begin
            $fatal(1, "Live input routing");
        end
        for (int domain = 0; domain < CLOCK_COUNT; domain++) begin
            realtime rise_time;
            realtime fall_time;
            realtime finish_time;
            real period;
            if (!$value$plusargs($sformatf("CLOCK%0d_PERIOD_NS=%%f", domain), period)) begin
                $fatal(1, "Missing clock period for domain %0d", domain);
            end
            @(posedge clocks[domain]);
            rise_time = $realtime;
            @(negedge clocks[domain]);
            fall_time = $realtime;
            @(posedge clocks[domain]);
            finish_time = $realtime;
            // 0.03 ns permits 30 ps of UNISIM edge rounding.
            if (finish_time - rise_time < period - 0.03 || finish_time - rise_time > period + 0.03 ||
                fall_time - rise_time < period / 2 - 0.03 || fall_time - rise_time > period / 2 + 0.03) begin
                $fatal(1, "Domain %0d period/duty %f/%f", domain,
                    finish_time - rise_time, fall_time - rise_time);
            end
        end
        #2;
        CPU_RESETN = 0;
        #0.001;
        if (|resets || ja !== 8'bzzzzzzzz || jb !== 8'bzzzzzzzz) begin
            $fatal(1, "Reset assertion leaves pads active");
        end
        #200;
        CPU_RESETN = 1;
        wait (&resets);
        repeat (6) begin
            @(negedge CLK_100MHZ);
        end
        if (dut.io_shared !== sw) begin
            $fatal(1, "Restart sample");
        end
        $display("PASS prism_system_fpga_tb CLOCK_COUNT=%0d", CLOCK_COUNT);
        $finish;
    end

    initial begin
        #200000;
        $fatal(1, "Board clock/reset timeout");
    end
endmodule
