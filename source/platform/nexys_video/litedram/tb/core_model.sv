// Pin-compatible digital model of the generated core for the board wrapper
// bench. The bench controls lock and calibration results independently.
module prism_litedram (
    input  wire          clk,
    output wire   [14:0] ddram_a,
    output wire    [2:0] ddram_ba,
    output wire          ddram_cas_n,
    output wire          ddram_cke,
    output wire          ddram_clk_n,
    output wire          ddram_clk_p,
    output wire          ddram_cs_n,
    output wire    [1:0] ddram_dm,
    inout  wire   [15:0] ddram_dq,
    inout  wire    [1:0] ddram_dqs_n,
    inout  wire    [1:0] ddram_dqs_p,
    output wire          ddram_odt,
    output wire          ddram_ras_n,
    output wire          ddram_reset_n,
    output wire          ddram_we_n,
    output wire          init_done,
    output wire          init_error,
    output wire          pll_locked,
    input  wire          rst,
    input  wire    [7:0] uart_rx_data,
    output wire          uart_rx_ready,
    input  wire          uart_rx_valid,
    output wire    [7:0] uart_tx_data,
    input  wire          uart_tx_ready,
    output wire          uart_tx_valid,
    output wire          user_clk,
    output wire          user_port_memory_ack,
    input  wire   [24:0] user_port_memory_adr,
    input  wire          user_port_memory_cyc,
    output logic [127:0] user_port_memory_dat_r,
    input  wire  [127:0] user_port_memory_dat_w,
    output wire          user_port_memory_err,
    input  wire   [15:0] user_port_memory_sel,
    input  wire          user_port_memory_stb,
    input  wire          user_port_memory_we,
    output wire          user_rst
);
    logic locked;
    logic calibrated;
    logic failed;
    logic pending;
    logic accept;
    logic [127:0] storage[bit [24:0]];

    assign pll_locked = locked;
    assign init_done = calibrated;
    assign init_error = failed;
    assign user_clk = clk;
    assign user_rst = rst || !locked;
    assign user_port_memory_ack = pending && user_port_memory_cyc;
    assign user_port_memory_err = 1'b0;

    assign accept = !user_rst && calibrated && !failed && !pending &&
        user_port_memory_cyc && user_port_memory_stb;

    always @(posedge clk) begin
        pending <= accept;
        if (accept && !user_port_memory_we) begin
            user_port_memory_dat_r <= storage[user_port_memory_adr];
        end
        if (user_port_memory_ack && user_port_memory_we) begin
            for (int i = 0; i < 16; i++) begin
                if (user_port_memory_sel[i]) begin
                    storage[user_port_memory_adr][8*i +: 8] = user_port_memory_dat_w[8*i +: 8];
                end
            end
        end
    end
endmodule
