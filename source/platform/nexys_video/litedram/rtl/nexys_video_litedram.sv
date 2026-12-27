// LiteDRAM generates mem_clk and trains the PHY from ref_clk. Its private
// calibration CPU executes from its own ROM. The Prism reset releases after
// calibration succeeds and never interrupts refresh or restarts training.
module nexys_video_litedram (
    input logic ref_clk,
    input logic cold_n_rst,
    output wire mem_clk,
    output wire mem_ready,
    input logic mem_n_rst,
    input logic mem_valid,
    input logic mem_write,
    input logic [31:0] mem_address,
    input logic [7:0] mem_byte_enable,
    input logic [63:0] mem_write_data,
    output wire mem_complete,
    output wire mem_error,
    output wire [63:0] mem_read_data,
    output wire [14:0] ddram_a,
    output wire [2:0] ddram_ba,
    output wire ddram_cas_n,
    output wire ddram_cke,
    output wire ddram_clk_n,
    output wire ddram_clk_p,
    output wire [1:0] ddram_dm,
    inout wire [15:0] ddram_dq,
    inout wire [1:0] ddram_dqs_n,
    inout wire [1:0] ddram_dqs_p,
    output wire ddram_odt,
    output wire ddram_ras_n,
    output wire ddram_reset_n,
    output wire ddram_we_n
);
    wire init_done;
    wire init_error;
    wire locked;
    wire user_rst;
    wire cycle;
    wire write;
    wire [24:0] address;
    wire [15:0] lanes;
    wire [127:0] data;
    wire ack;
    wire error;
    wire [127:0] result;

    assign mem_ready = locked && !user_rst && init_done && !init_error;

    litedram_port port (
        .clk(mem_clk), .controller_n_rst(!user_rst), .mem_n_rst, .mem_valid(mem_valid && mem_ready),
        .mem_write, .mem_address, .mem_byte_enable, .mem_write_data,
        .mem_complete, .mem_error, .mem_read_data,
        .cycle, .write, .address, .lanes, .data, .ack, .error, .result
    );

    prism_litedram core (
        .clk(ref_clk), .rst(!cold_n_rst), .user_clk(mem_clk), .user_rst,
        .init_done, .init_error, .pll_locked(locked),
        .uart_rx_valid(1'b0), .uart_rx_data(8'b0), .uart_rx_ready(),
        .uart_tx_ready(1'b1), .uart_tx_data(), .uart_tx_valid(),
        .user_port_memory_cyc(cycle), .user_port_memory_stb(cycle),
        .user_port_memory_we(write), .user_port_memory_adr(address),
        .user_port_memory_sel(lanes), .user_port_memory_dat_w(data),
        .user_port_memory_ack(ack), .user_port_memory_err(error),
        .user_port_memory_dat_r(result),
        .ddram_cs_n(),
        .ddram_a,
        .ddram_ba,
        .ddram_cas_n,
        .ddram_cke,
        .ddram_clk_n,
        .ddram_clk_p,
        .ddram_dm,
        .ddram_dq,
        .ddram_dqs_n,
        .ddram_dqs_p,
        .ddram_odt,
        .ddram_ras_n,
        .ddram_reset_n,
        .ddram_we_n
    );
endmodule
