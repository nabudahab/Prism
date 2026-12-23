`timescale 1ns/1ps
`include "tile_selection.vh"
`include "datapath_report_if.vh"
`include "directed_env.sv"

// Minor datapath alone on bench models of icache_if and dcache_if, without
// caches. PROGRAM selects the RAM-image harness (verification_env.sv with
// USE_TILE = 0), whose responses all take +LATENCY cycles. Otherwise each
// directed case is a directed_env.sv instance with USE_TILE = 0 running its
// datapath_tb_<case>.svh: latency, fault, redirect, halt and interrupt. Each
// varies what only the port models control (response latency per access,
// held misses, access faults on either port, the timing of redirects,
// flushed and interrupt sources) and directed_env checks the hart's port
// obligations and the retirement stream in every run.
// Run: make sim source/core_tiles/minor/core.toml BENCH=datapath_tb CASE=directed
module datapath_tb #(
    parameter bit PROGRAM = 0
);
    if (PROGRAM) begin : program_case
        `include "datapath_tb_program.svh"
    end
    else begin : directed
        directed_env #(.CASE("latency"), .USE_TILE(0)) latency();
        directed_env #(.CASE("fault"), .USE_TILE(0)) fault();
        directed_env #(.CASE("redirect"), .USE_TILE(0)) redirect();
        directed_env #(.CASE("halt"), .USE_TILE(0)) halt();
        directed_env #(.CASE("interrupt"), .USE_TILE(0)) interrupt();

        initial begin
            wait (latency.done);
            wait (fault.done);
            wait (redirect.done);
            wait (halt.done);
            wait (interrupt.done);
            $display("PASS datapath_tb: every directed case");
            $finish;
        end
    end
endmodule
