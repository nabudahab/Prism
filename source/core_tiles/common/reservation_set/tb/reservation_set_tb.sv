`timescale 1ns/1ps
`include "riscv_pkg.vh"

// reservation_set trials, each with its own 10 ns clock and DUT. Each trial
// checks that reset leaves no reservation, that reserve covers exactly the
// aligned set containing its address (both set boundaries and bit 31), that
// clear drops it, that reserve wins over clear on the same edge, that a second
// reserve replaces the first, that invalidate drops it exactly when its
// INVALIDATE_BYTES region overlaps the reserved set regardless of the address
// presented on that edge, that reserve wins over a matching invalidate on the
// same edge and that n_rst clears asynchronously.
// RESERVATION_BYTES=4, INVALIDATE_BYTES=4: word set cleared by word lookups.
// RESERVATION_BYTES=4, INVALIDATE_BYTES=16: word set cleared by line lookups, as Base and Singlecycle use.
// RESERVATION_BYTES=16, INVALIDATE_BYTES=4: the size of a coherent cache line, with word lookups.
// RESERVATION_BYTES=2**30, INVALIDATE_BYTES=2**30: the largest power of two
// an int holds; four sets cover the address space.
// Case files beside this bench use reservation_set_tb_<case>.svh.
// Cases: ranges across parameter trials.
// Run: make sim source/core_tiles/common/reservation_set/component.toml BENCH=reservation_set_tb
module reservation_set_tb;
    import riscv_pkg::*;
    localparam int TRIALS = 4;
    localparam int SIZES[TRIALS] = '{4, 4, 16, 1 << 30};
    localparam int REGIONS[TRIALS] = '{4, 16, 4, 1 << 30};
    bit [TRIALS-1:0] done;

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        `include "reservation_set_tb_ranges.svh"
    end

    initial begin
        fork
            wait (&done);
            begin
                #10000;
                $fatal(1, "Timed out");
            end
        join_any
        $display("PASS reservation_set_tb: all trials");
        $finish;
    end
endmodule
