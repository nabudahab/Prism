`timescale 1ns/1ps
`include "register_file_if.vh"

// Compare each register file against a scoreboard before and after the write
// edge. Read every register after reset before any write, and after writes
// held through reset. Check independent writes, zero overwriting a nonzero
// value on the next edge, collisions, a lone write after a collision, invalid
// addresses, constant values and reset with writes enabled. Pulse reset
// between rising edges to distinguish asynchronous clear from synchronous
// clear and retained state.
// Trials 0–1: Base RV32I and RV32E with WB forwarding and reset. Trial 1
// drives write_enable low throughout reset, as Base does.
// Trials 2–3: Singlecycle RV32I and RV32E with initialized RAM constants
// and stored reads.
// Trials 4–5: Five 129-bit words, sparse constants, four reads and three writes.
// Trial 6: One writable bit with one read and one write.
// Trial 7: Three hardwired 64-bit words and overlapping write requests.
// Trials 8–9: Five 64-bit words with a nonzero constant at address zero,
// with stored reads and with write forwarding.
// Trial 10: Sparse nonzero RAM constants with write forwarding.
// Trials 11–12: Base RV32I and RV32E with synchronous reset.
// Trials 13–18 set BANKED_RAM:
// Trial 13: Minor's 32 words, five reads and two writes with asynchronous reset.
// Trial 14: Sixteen words behind five-bit addresses, synchronous reset and forwarding.
// Trial 15: 32 words without a reset.
// Trials 16–17: Five 129-bit words, sparse constants, four reads and three
// writes, with asynchronous reset and forwarding and without either.
// Trial 18: One write port, synchronous reset and a nonzero constant at address zero.
// Trial 19: Trial 10's storage with eleven positional parameters, through
// WRITE_ENABLE_LOW_IN_RESET, and that flag set. A parameter inserted before
// the flag takes its value here.
// Run: make sim source/core_tiles/common/register_file/component.toml
module register_file_tb;
    localparam int TRIALS = 20;
    localparam int COUNTS[TRIALS] = '{32, 16, 32, 16, 5, 5, 1, 3, 5, 5, 5, 32, 16, 32, 16, 32, 5, 5, 5, 5};
    localparam int WIDTHS[TRIALS] = '{32, 32, 32, 32, 129, 129, 1, 64, 64, 64, 64, 32, 32, 32, 32, 32, 129, 129,
        64, 64};
    localparam int READ_COUNTS[TRIALS] = '{2, 2, 2, 2, 4, 4, 1, 2, 3, 3, 3, 2, 2, 5, 2, 3, 4, 4, 2, 3};
    localparam int WRITE_COUNTS[TRIALS] = '{1, 1, 1, 1, 3, 3, 1, 2, 1, 1, 1, 1, 1, 2, 2, 2, 3, 3, 1, 1};
    localparam int ADDRESS_WIDTHS[TRIALS] = '{5, 5, 5, 5, 3, 3, 1, 2, 3, 3, 3, 5, 5, 5, 5, 5, 3, 3, 3, 3};
    localparam string RESET_MODES[TRIALS] = '{
        "async", "async", "none", "none", "async", "none", "none", "async", "none", "none", "none", "sync", "sync",
        "async", "sync", "none", "async", "none", "sync", "none"
    };
    localparam bit FORWARDING_MODES[TRIALS] = '{1, 1, 0, 0, 0, 1, 0, 1, 0, 1, 1, 1, 1, 0, 1, 0, 1, 0, 0, 1};
    localparam bit RAM_CONSTANT_MODES[TRIALS] = '{0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 1};
    localparam int FIRST_BANKED_TRIAL = 13;
    localparam int POSITIONAL_TRIAL = 19;
    localparam bit [31:0] MASKS[TRIALS] = '{1, 1, 1, 1, 32'h0a, 32'h0a, 0, 32'h07, 1, 1, 32'h09, 1, 1,
        1, 1, 1, 32'h0a, 32'h0a, 1, 32'h09};
    bit [TRIALS-1:0] done;
    bit clk;

    always #5 clk = ~clk;

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        `include "register_file_tb_accesses.svh"
    end

    initial begin
        wait (&done);
        $display("PASS register_file_tb: all %0d configurations", TRIALS);
        $finish;
    end
endmodule
