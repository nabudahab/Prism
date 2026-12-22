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

    block_ram #(
        .WIDTH(RECORD_W),
        .WORDS(1 << INDEX_W)
    ) records (
        .clk(clk),
        .write_enable(write_enable),
        .write_address(write_index),
        .write_data({write_tag, write_data}),
        .read_enable(1'b1),
        .read_address(read_index),
        .read_data({read_tag, read_word})
    );
endmodule
`endif
