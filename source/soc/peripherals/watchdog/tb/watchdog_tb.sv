`timescale 1ns/1ps
`include "mmio_if.vh"

// watchdog_tb runs four watchdog_trial instances concurrently, one per
// combination of the keys below, and the exempt_words case once.
// Each trial owns a watchdog driven through mmio_if with a manually advanced
// clock. An absolute-edge deadline model checks completed responses, irq and
// reset_request at every edge, without hierarchical access or
// forced DUT signals. Directed phases (lane geometry, address isolation, byte
// merge and configuration validation, valid gating, feed and disable priority,
// failed feeds including every single-bit key error, pending capture, a
// warning threshold sharing the low half of a 17-bit TIMEOUT,
// interrupt-only rearm, sticky expiry, asynchronous reset with a stopped
// clock, cause retention) precede 12000
// seeded adversarial MMIO choices.
// BASE_ADDRESS 0x40060000: the DUT's default parameter value.
// BASE_ADDRESS 0x50060108: an override aligned to eight bytes only.
// SEED 0x19a4c2d7, 0x8e67b105: xorshift32 seeds of the adversarial stream.
// exempt_words: a DUT at 0x50060108 with EXEMPT_WORDS=2 and installed bits 0
// and 33 checks masked EXEMPT writes, the request-edge snapshot,
// reset_acknowledge after and during the bus.n_rst hold, and which state
// bus.n_rst and board_n_rst each clear.
// Each trial prints a TRIAL line, the case a CASE line, the bench one PASS line.
// +FOUR_STATE adds X/Z feed-key trials at expiry to every trial and needs a
// four-state simulator; make sim passes no plusargs. With Xsim, from the
// repository root:
//   mkdir -p build/watchdog-xsim && cd build/watchdog-xsim
//   xvlog --sv -i ../../source/contracts/packages -i ../../source/soc/interfaces \
//       -i ../../source/soc/peripherals/watchdog/tb \
//       ../../source/soc/peripherals/watchdog/rtl/watchdog.sv \
//       ../../source/soc/peripherals/watchdog/tb/watchdog_tb.sv
//   xelab --timescale 1ns/1ps watchdog_tb -s watchdog_tb
//   xsim watchdog_tb -R --testplusarg FOUR_STATE
// Case files beside this bench use watchdog_tb_<case>.svh.
// Cases: deadline, exempt_words.
// Run: make sim source/soc/peripherals/watchdog/component.toml BENCH=watchdog_tb
module watchdog_tb;
    localparam logic [1:0][31:0] BASES = {32'h50060108, 32'h40060000};
    localparam logic [1:0][31:0] SEEDS = {32'h8e67b105, 32'h19a4c2d7};

    wire [3:0] trial_done; // bit 2*base + seed

    for (genvar base = 0; base < 2; base++) begin : bases
        for (genvar seed = 0; seed < 2; seed++) begin : seeds
            watchdog_trial #(
                .BASE_ADDRESS(BASES[base]),
                .SEED(SEEDS[seed])
            ) trial (
                .done(trial_done[2 * base + seed])
            );
        end
    end

    // exempt_words: the EXEMPT_WORDS=2 case keyed above, on its own clock,
    // which stops once the case is done.
    if (1) begin : exempt_words
        `include "watchdog_tb_exempt_words.svh"
    end

    initial begin
        wait (&trial_done && exempt_words.done);
        $display("PASS: watchdog_tb 4 trials and exempt_words");
        $finish;
    end

    initial begin
        #1000000; // 1 ms, over four times the longest trial
        $fatal(1, "Watchdog bench timeout");
    end
endmodule

`include "watchdog_tb_deadline.svh"
