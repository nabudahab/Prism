// Board-adapter environment: expose sampled switches and their complement with
// half-bank enables gated by peripheral reset. The board bench checks pads
// and clocks independently of CPU execution; the generated board adapter instantiates this prism_system.
// The runner defines PERIPHERAL_RESET as the reset port of the peripherals' clock
// domain, which is a CPU domain when both clocks have the same rate.
module prism_system (
    input wire cpu0_clk,
    input wire cpu1_clk,
    input wire cpu2_clk,
    input wire cpu3_clk,
    input wire cpu4_clk,
    input wire cpu5_clk,
    input wire peripheral_clk,
    input wire cpu0_n_rst,
    input wire cpu1_n_rst,
    input wire cpu2_n_rst,
    input wire cpu3_n_rst,
    input wire cpu4_n_rst,
    input wire cpu5_n_rst,
    input wire peripheral_n_rst,
    input wire [7:0] shared,
    output wire [7:0] left_out,
    output wire [7:0] left_oe,
    output wire [7:0] right_out,
    output wire [7:0] right_oe,
    input wire [`LEFT_DEBUG_ADDR_W-1:0] left_dbg_addr,
    input wire [`RIGHT_DEBUG_ADDR_W-1:0] right_dbg_addr,
    input wire left_dbg_write,
    input wire right_dbg_write,
    input wire [31:0] left_dbg_data_in,
    input wire [31:0] right_dbg_data_in,
    output wire [31:0] left_dbg_data,
    output wire [31:0] right_dbg_data,
    output wire left_halted,
    output wire right_halted
);
    assign left_out = shared;
    assign right_out = ~shared;
    assign left_oe = `PERIPHERAL_RESET ? 8'h0f : 8'h00;
    assign right_oe = `PERIPHERAL_RESET ? 8'hf0 : 8'h00;
    assign left_dbg_data = 0;
    assign right_dbg_data = 0;
    assign left_halted = 0;
    assign right_halted = 0;
endmodule
