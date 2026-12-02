`timescale 1ns/1ps
`include "mmio_if.vh"
`include "memory_map_pkg.vh"

// Independent controller cases use synchronous MMIO stimulus on a 100-MHz
// clock with asynchronous active-low reset. Checks cover MSIP aliases, RO
// errors, byte enables, absent harts, reset, reserved offsets and external claims.
// arbitration: seven installed sources check registered latency, stale winners,
// adjacent claims, sampled priorities, ties, byte masks, nested service, ENABLE
// alias reads, out-of-range completions, in-service sources across a mask cycle
// notification while writes occupy every clock, and warm reset of programmed priorities.
// Case files beside this bench use irq_controller_tb_<case>.svh.
// Cases: msip, arbitration.
// Run: make sim source/soc/peripherals/interrupt_controller/component.toml BENCH=irq_controller_tb
module irq_controller_tb;
    logic [4:0] done = '0;
    for (genvar trial = 0; trial < 4; trial++) begin : cases
        `include "irq_controller_tb_msip.svh"
    end
    if (1) begin : arbitration
        `include "irq_controller_tb_arbitration.svh"
    end

    initial begin
        wait (&done);
        $finish;
    end
endmodule
