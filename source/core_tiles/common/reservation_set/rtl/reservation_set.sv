`ifndef RESERVATION_SET
`define RESERVATION_SET
`include "riscv_pkg.vh"

// One hart's LR/SC reservation. The reservation set is the naturally aligned
// block of RESERVATION_BYTES bytes containing an address. RESERVATION_BYTES is
// a power of two of at least 4, because an LR.W reserves the whole word it
// reads. A larger set can match a coherent cache line, because snoops
// identify whole lines.
// INVALIDATE_BYTES, also a power of two, is the size of the aligned region
// that invalidate_address names: a hart that shares memory drives invalidate
// from other requesters' line lookups and sets it to the line size.
// reserve records the set containing address at a rising clk edge. clear
// drops it, and so does invalidate when its region overlaps the set. reserve
// has priority on the same edge. match is combinational and reports a valid
// reservation whose set contains address. Asynchronous active-low n_rst
// clears the reservation.
module reservation_set #(
    parameter int RESERVATION_BYTES = 4,
    parameter int INVALIDATE_BYTES = RESERVATION_BYTES
) (
    input logic clk,
    input logic n_rst,
    input logic reserve, // LR retirement
    input logic clear, // SC retirement, successful or not
    input logic invalidate, // another requester looks up invalidate_address
    input riscv_pkg::word_t invalidate_address,
    input riscv_pkg::word_t address,
    output logic match
);
    localparam int OFFSET_BITS = $clog2(RESERVATION_BYTES); // address bits inside one set
    // Address bits above both the set and the invalidated region decide overlap.
    localparam int OVERLAP_BITS = $clog2(INVALIDATE_BYTES) > OFFSET_BITS ? $clog2(INVALIDATE_BYTES) : OFFSET_BITS;
    logic valid;
    logic [31:OFFSET_BITS] reserved_set; // address bits that name the set
    logic invalidated; // invalidate names a region that overlaps the reserved set

    if (RESERVATION_BYTES < 4 || (RESERVATION_BYTES & (RESERVATION_BYTES - 1)) != 0) begin : unsupported_size
        $error("RESERVATION_BYTES=%0d must be a power of two of at least 4", RESERVATION_BYTES);
    end

    if (INVALIDATE_BYTES < 1 || (INVALIDATE_BYTES & (INVALIDATE_BYTES - 1)) != 0) begin : unsupported_region
        $error("INVALIDATE_BYTES=%0d must be a power of two", INVALIDATE_BYTES);
    end

    assign invalidated = invalidate && invalidate_address[31:OVERLAP_BITS] == reserved_set[31:OVERLAP_BITS];

    assign match = valid && reserved_set == address[31:OFFSET_BITS];

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            valid <= 1'b0;
            reserved_set <= '0;
        end
        else if (reserve) begin
            valid <= 1'b1;
            reserved_set <= address[31:OFFSET_BITS];
        end
        else if (clear || invalidated) begin
            valid <= 1'b0;
        end
    end
endmodule
`endif
