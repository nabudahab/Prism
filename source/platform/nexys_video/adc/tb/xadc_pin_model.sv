// Pin-compatible XADC substitute for adversarial digital protocol tests. The
// bench controls EOC, CHANNEL, DO, DRDY and JTAGBUSY independently through model_*
// variables; DEN/DADDR are observed at DCLK. Conversion physics are outside this
// model. nexys_video_adc_tb includes this file unless VENDOR_XADC is defined;
// CASE="vendor" needs AMD's XADC model in its place.
// Run: make sim source/platform/nexys_video/adc/component.toml BENCH=nexys_video_adc_tb
module XADC #(
    parameter logic [15:0] INIT_40 = 0,
    parameter logic [15:0] INIT_41 = 0,
    parameter logic [15:0] INIT_42 = 16'h0800,
    parameter logic [15:0] INIT_48 = 0,
    parameter logic [15:0] INIT_49 = 0,
    parameter logic [15:0] INIT_4A = 0,
    parameter logic [15:0] INIT_4B = 0,
    parameter logic [15:0] INIT_4C = 0,
    parameter logic [15:0] INIT_4D = 0,
    parameter logic [15:0] INIT_4E = 0,
    parameter logic [15:0] INIT_4F = 0,
    parameter SIM_DEVICE = "7SERIES"
) (
    output logic [7:0] ALM,
    output logic BUSY,
    output logic [4:0] CHANNEL,
    output logic [15:0] DO,
    output logic DRDY,
    output logic EOC,
    output logic EOS,
    output logic JTAGBUSY,
    output logic JTAGLOCKED,
    output logic JTAGMODIFIED,
    output logic [4:0] MUXADDR,
    output logic OT,
    input logic CONVST,
    input logic CONVSTCLK,
    input logic [6:0] DADDR,
    input logic DCLK,
    input logic DEN,
    input logic [15:0] DI,
    input logic DWE,
    input logic RESET,
    input logic [15:0] VAUXN,
    input logic [15:0] VAUXP,
    input logic VN,
    input logic VP
);
    logic [4:0] model_channel = 0;
    logic [15:0] model_data = 0;
    logic model_ready = 0;
    logic model_eoc = 0;
    logic model_jtag_busy = 0;
    int launches = 0;
    logic [6:0] last_address = 0;

    assign CHANNEL = model_channel;
    assign DO = model_data;
    assign DRDY = model_ready;
    assign EOC = model_eoc;
    assign JTAGBUSY = model_jtag_busy;
    assign ALM = 0;
    assign BUSY = 0;
    assign EOS = 0;
    assign JTAGLOCKED = 0;
    assign JTAGMODIFIED = 0;
    assign MUXADDR = 0;
    assign OT = 0;

    initial begin
        if (INIT_40 != 16'h0000 || INIT_41 != 16'h2fff || INIT_42[7:0] != 0 ||
            INIT_48 != 16'h4f01 || INIT_49 != 16'h0001 || INIT_4A != 0 || INIT_4B != 0 ||
            INIT_4C != 0 || INIT_4D != 0 || INIT_4E != 16'h0800 || INIT_4F != 16'h0001 ||
            SIM_DEVICE != "7SERIES") begin
            $fatal(1, "XADC scan/mode initialization differs from the reviewed contract");
        end
    end

    always @(posedge DCLK) begin
        if (DWE !== 0 || DI !== 0 || VAUXP[15:1] !== 0 || VAUXN[15:1] !== 0 ||
            CONVST !== 0 || CONVSTCLK !== 0) begin
            $fatal(1, "XADC read-only continuous-scan wiring");
        end
        if (!RESET && DEN) begin
            launches = launches + 1;
            last_address = DADDR;
        end
    end
endmodule
