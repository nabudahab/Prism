// Bridges the hard 7-series XADC to the ADC sample interface in docs/adc.md.
// clk drives DCLK and all sample/control signals; n_rst is asynchronous, active
// low and also resets XADC. ADC_CLOCK_DIVIDER is 2..255; choose clk/divider in
// the device's ADCCLK range (default 4: 100 MHz / 4 = 25 MHz).
// vp/vn connect the dedicated unipolar analog pair; vauxp0/vauxn0 connect VAUX0.
// The scan runs continuously; adc_enable gates delivery. adc_channel_select
// chooses IDs 0, 1, 2, 3, 6 or 16 (VAUX0).
// adc_sample_valid pulses for one clk with a latched channel tag and the 12-bit
// conversion in adc_sample[15:4]; bits [3:0] are zero. Other EOCs while a read is
// outstanding are skipped. Disabling or selecting another channel during the
// read cancels delivery even if the controls return before DRDY. Missing DRDY
// holds the read until reset; keep JTAG from taking exclusive DRP ownership.
module nexys_video_adc #(
    parameter int unsigned ADC_CLOCK_DIVIDER = 4
) (
    input logic clk,
    input logic n_rst,
    input logic vp,
    input logic vn,
    input logic vauxp0,
    input logic vauxn0,
    input logic adc_enable,
    input logic [4:0] adc_channel_select,
    output logic [15:0] adc_sample,
    output logic [4:0] adc_sample_channel,
    output logic adc_sample_valid
);
    // RESET_RELEASE waits for the primitive reset; IDLE admits one selected EOC.
    // WAIT_RESULT owns the DRP response; WAIT_RELEASE requires DRDY low before
    // another launch.
    typedef enum logic [1:0] {RESET_RELEASE, IDLE, WAIT_RESULT, WAIT_RELEASE} state_t;
    state_t state;
    logic [4:0] channel;
    logic eoc;
    logic drdy;
    logic jtag_busy;
    logic [15:0] drp_data;
    logic den;
    logic xadc_reset;
    logic [4:0] pending_channel; // channel captured with DEN, independent of later CHANNEL
    logic pending_cancelled; // sticky until the next launch or reset
    logic supported_channel;

    initial begin
        if (ADC_CLOCK_DIVIDER < 2 || ADC_CLOCK_DIVIDER > 255) begin
            $fatal(1, "ADC_CLOCK_DIVIDER must be in 2..255");
        end
    end

    // The sequence also reports calibration (channel 8); only the six
    // measurement channels launch a status-register read.
    always_comb begin
        case (channel)
            5'd0, 5'd1, 5'd2, 5'd3, 5'd6, 5'd16: begin
                supported_channel = 1'b1;
            end

            default: begin
                supported_channel = 1'b0;
            end
        endcase
    end

    // EOC identifies the status register to read. DEN lasts one clock because
    // the launch edge leaves IDLE; JTAGBUSY and DRDY must both be low at launch.
    assign den = state == IDLE && !drdy && !jtag_busy &&
                 eoc && adc_enable && supported_channel && channel == adc_channel_select;

    XADC #(
        .INIT_40(16'h0000), // continuous timing, averaging off
        .INIT_41(16'h2fff), // continuous sequence, calibration corrections on, alarms masked
        .INIT_42({8'(ADC_CLOCK_DIVIDER), 8'h00}), // CD[7:0] in bits 15:8; all blocks powered
        .INIT_48(16'h4f01), // calibration[0], temperature[8], VCCINT[9], VCCAUX[10], VP/VN[11], VCCBRAM[14]
        .INIT_49(16'h0001), // VAUX0 selection uses bit 0
        .INIT_4A(16'h0000), // on-chip channel averaging off
        .INIT_4B(16'h0000), // auxiliary channel averaging off
        .INIT_4C(16'h0000), // dedicated analog channel unipolar
        .INIT_4D(16'h0000), // auxiliary analog channels unipolar
        .INIT_4E(16'h0800), // VP/VN bit 11 extends acquisition to 10 ADCCLKs
        .INIT_4F(16'h0001), // VAUX0 bit 0 requests ten ADCCLK acquisition cycles
        .SIM_DEVICE("7SERIES")
    ) xadc (
        .DCLK(clk),
        .RESET(xadc_reset),
        .DADDR({2'b0, channel}), // status-register address equals the conversion channel ID
        .DEN(den),
        .DWE(1'b0),
        .DI(16'b0),
        .DO(drp_data),
        .DRDY(drdy),
        .EOC(eoc),
        .CHANNEL(channel),
        .JTAGBUSY(jtag_busy),
        .VP(vp),
        .VN(vn),
        .VAUXP({15'b0, vauxp0}),
        .VAUXN({15'b0, vauxn0}),
        .CONVST(1'b0),
        .CONVSTCLK(1'b0),
        .ALM(),
        .BUSY(),
        .EOS(),
        .JTAGLOCKED(),
        .JTAGMODIFIED(),
        .MUXADDR(),
        .OT()
    );

    // Match the primitive's active-high reset without routing n_rst through
    // a data LUT. This flop drives only the hard block's reset pin.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            xadc_reset <= 1'b1;
        end
        else begin
            xadc_reset <= 1'b0;
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            state <= RESET_RELEASE;
            pending_channel <= 5'b0;
            pending_cancelled <= 1'b0;
            adc_sample <= 16'b0;
            adc_sample_channel <= 5'b0;
            adc_sample_valid <= 1'b0;
        end
        else begin
            adc_sample_valid <= 1'b0;
            case (state)
                RESET_RELEASE: begin
                    state <= IDLE;
                end

                // Capture the tag on the same edge as the primitive captures
                // DADDR. CHANNEL may move before the response becomes ready.
                IDLE: begin
                    if (den) begin
                        pending_channel <= channel;
                        pending_cancelled <= 1'b0;
                        state <= WAIT_RESULT;
                    end
                end

                // Remember any sampled control mismatch, including a temporary
                // one. Current controls also qualify the DRDY edge itself.
                WAIT_RESULT: begin
                    if (!adc_enable || adc_channel_select != pending_channel) begin
                        pending_cancelled <= 1'b1;
                    end
                    // DO is meaningful only with DRDY; normalize its low four
                    // unspecified conversion bits before exposing the sample.
                    if (drdy) begin
                        if (adc_enable && adc_channel_select == pending_channel && !pending_cancelled) begin
                            adc_sample <= {drp_data[15:4], 4'b0};
                            adc_sample_channel <= pending_channel;
                            adc_sample_valid <= 1'b1;
                        end
                        state <= WAIT_RELEASE;
                    end
                end

                // A stretched response owns the port until DRDY is sampled low.
                WAIT_RELEASE: begin
                    if (!drdy) begin
                        state <= IDLE;
                    end
                end

                // Recover an invalid state through the normal launch gate.
                default: begin
                    state <= IDLE;
                end
            endcase
        end
    end
endmodule
