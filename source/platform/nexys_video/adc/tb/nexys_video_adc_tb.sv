`timescale 1ns/1ps

// The pin model takes the XADC primitive's place for CASE="digital".
// Define VENDOR_XADC when compiling AMD's XADC model instead.
`ifndef VENDOR_XADC
`include "xadc_pin_model.sv"
`endif

// nexys_video_adc driven through the digital XADC pin model or AMD's XADC model.
// CASE="digital" (default): three trials, each with its own adapter, pin model,
// 100-MHz clock and asynchronous reset; the bench passes when all three finish.
// divider_4: ADC_CLOCK_DIVIDER=4, 100 MHz / 4 = 25 MHz conversion clock.
// divider_2: ADC_CLOCK_DIVIDER=2, the minimum legal divider.
// divider_255: ADC_CLOCK_DIVIDER=255, the maximum legal divider.
// Each trial drives the pin model's EOC, CHANNEL, DO, DRDY and JTAGBUSY on falling
// edges and checks INIT_42 divider placement, VAUX0 pin placement, filtering of
// unsupported channels, launch and tag ownership, delayed and missing DRDY,
// cancellation, JTAGBUSY and asynchronous reset. The pin model checks the other
// INIT_* values and the read-only DRP wiring. It ignores ADCCLK and supplies no
// voltages, so the divider trials differ only in INIT_42.
// CASE="vendor": one adapter at the default divider with AMD's unisims XADC model;
// design.txt holds VP/VN at 0.5 V and VAUX0 at 0.25 V. Checks scan membership,
// delivery, disable gating, DRP ownership and half/quarter-scale conversions.
// Case files beside this bench use nexys_video_adc_tb_<case>.svh.
// Run: make sim source/platform/nexys_video/adc/component.toml BENCH=nexys_video_adc_tb
// Run CASE="vendor" with Vivado's simulator; no Make target runs it. In an empty
// directory, with Vivado's settings64.sh sourced and REPO set to the repository
// root, create design.txt with these three lines:
//   TIME TEMP VCCINT VCCAUX VCCBRAM VP VN VAUXP[0] VAUXN[0]
//   0 25.0 1.0 1.8 1.0 0.5 0.0 0.25 0.0
//   2000000 25.0 1.0 1.8 1.0 0.5 0.0 0.25 0.0
// Then run:
//   xvlog $XILINX_VIVADO/data/verilog/src/glbl.v $XILINX_VIVADO/data/verilog/src/unisims/XADC.v
//   xvlog -sv -i $REPO/source/platform/nexys_video/adc/tb -d VENDOR_XADC $REPO/source/platform/nexys_video/adc/rtl/nexys_video_adc.sv $REPO/source/platform/nexys_video/adc/tb/nexys_video_adc_tb.sv
//   xelab nexys_video_adc_tb glbl -s adc_vendor -generic_top 'CASE="vendor"' --timescale 1ns/1ps
//   xsim adc_vendor -R
// Expect "PASS: nexys_video_adc_tb case=vendor" and no "DRC Error" line.
module nexys_video_adc_tb #(
    parameter string CASE = "digital"
);
    wire digital_done;
    wire vendor_done;

    if (CASE == "digital") begin : digital
        logic divider_4_done;
        logic divider_2_done;
        logic divider_255_done;

        nexys_video_adc_digital_trial #(.ADC_CLOCK_DIVIDER(4)) divider_4(.done(divider_4_done));
        nexys_video_adc_digital_trial #(.ADC_CLOCK_DIVIDER(2)) divider_2(.done(divider_2_done));
        nexys_video_adc_digital_trial #(.ADC_CLOCK_DIVIDER(255)) divider_255(.done(divider_255_done));
        assign digital_done = divider_4_done && divider_2_done && divider_255_done;
    end
    else begin : skip_digital
        assign digital_done = 1'b1;
    end

    if (CASE == "vendor") begin : vendor
        `include "nexys_video_adc_tb_vendor.svh"
    end
    else begin : skip_vendor
        assign vendor_done = 1'b1;
    end

    initial begin
        if (!(CASE == "digital" || CASE == "vendor")) begin
            $fatal(1, "Unknown ADC CASE=%s", CASE);
        end
        wait (digital_done && vendor_done);
        $display("PASS: nexys_video_adc_tb case=%s", CASE);
        $finish;
    end
endmodule

`include "nexys_video_adc_tb_digital.svh"
