`ifndef DCACHE_WORD_BANK
`define DCACHE_WORD_BANK

`include "riscv_pkg.vh"

// Each row packs a line tag above one RV32 data word. Independent synchronous
// read and write ports share clk; both outputs describe the preceding read edge.
// The caller owns reset validity and bypasses read/write address collisions.
// The caller sizes TAG_W to fit the record in a 72-bit simple-dual-port word.
module dcache_word_bank #(
    parameter int INDEX_W = 4,
    parameter int TAG_W = 25
) (
    input logic clk,
    input logic [INDEX_W-1:0] read_index,
    input logic [INDEX_W-1:0] write_index,
    input logic write_enable,
    input logic [TAG_W-1:0] write_tag,
    input riscv_pkg::word_t write_data,
    output logic [TAG_W-1:0] read_tag,
    output riscv_pkg::word_t read_word
);
    localparam int RECORD_W = TAG_W + 32;
    (* ram_style = "block" *) logic [RECORD_W-1:0] records [0:(1 << INDEX_W)-1];
    logic [RECORD_W-1:0] read_record;

    always_ff @(posedge clk) begin
        if (write_enable) begin
            records[write_index] <= {write_tag, write_data};
        end
        read_record <= records[read_index];
    end

    assign {read_tag, read_word} = read_record;
endmodule
`endif
