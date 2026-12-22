`ifndef DCACHE_WORD_BANK
`define DCACHE_WORD_BANK

`include "riscv_pkg.vh"

// Each row packs a line tag above one RV32 data word. Independent synchronous
// read and write ports share clk; both outputs describe the preceding read edge.
// The caller owns reset validity and bypasses read/write address collisions.
// Banks of up to 64 rows, the depth of one LUT, use lut_ram behind an output
// register, which has a shorter clock-to-output delay than block RAM. Deeper
// banks use block_ram, whose 72-bit simple-dual-port word bounds TAG_W.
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

    if (INDEX_W <= 6) begin : rows
        logic [RECORD_W-1:0] read_record; // row at read_index before the read edge

        lut_ram #(
            .WIDTH(RECORD_W),
            .ADDRESS_WIDTH(INDEX_W)
        ) records (
            .clk(clk),
            .write_enable(write_enable),
            .write_address(write_index),
            .write_data({write_tag, write_data}),
            .read_address(read_index),
            .read_data(read_record)
        );

        always_ff @(posedge clk) begin
            {read_tag, read_word} <= read_record;
        end
    end
    else begin : rows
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
    end
endmodule
`endif
