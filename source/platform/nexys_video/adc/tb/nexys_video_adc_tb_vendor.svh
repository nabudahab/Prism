// An adapter receives voltages from the AMD XADC model. Check scan membership, conversion
// values, disable gating and DRP ownership.
// Compile the vendor sources and prepare design.txt as described in the bench header.
// Run: xelab nexys_video_adc_tb glbl -s adc_vendor -generic_top 'CASE="vendor"' --timescale 1ns/1ps && xsim adc_vendor -R

        logic done = 1'b0;
        assign vendor_done = done;
        logic clk = 0;
        logic n_rst = 0;
        logic enabled = 0;
        logic [4:0] selection = 3;
        logic [15:0] sample;
        logic [4:0] tag;
        logic valid;
        logic previous_den = 0;
        logic previous_valid = 0;
        logic owned = 0;
        logic [4:0] pending_tag;
        logic [31:0] seen = 0;
        int delivered [32];
        int eocs;
        int launches;
        int responses;

        nexys_video_adc dut (
            .clk(clk),
            .n_rst(n_rst),
            .vp(1'b0),
            .vn(1'b0),
            .vauxp0(1'b0),
            .vauxn0(1'b0),
            .adc_enable(enabled),
            .adc_channel_select(selection),
            .adc_sample(sample),
            .adc_sample_channel(tag),
            .adc_sample_valid(valid)
        );

        always begin
            #5 clk = !clk;
        end

        always @(posedge clk) begin
            bit expect_valid;
            bit [15:0] expect_data;
            bit [4:0] expect_tag;
            expect_valid = 0;
            expect_data = 0;
            expect_tag = 0;
            if (!n_rst) begin
                owned = 0;
                previous_den = 0;
                previous_valid = 0;
            end
            else begin
                if (vendor.dut.eoc) begin
                    seen[vendor.dut.channel] = 1;
                    eocs++;
                end
                if (vendor.dut.den) begin
                    if (previous_den || owned || vendor.dut.xadc.DADDR !== {2'b0, selection} || !vendor.dut.eoc) begin
                        $fatal(1, "Vendor DRP launch ownership/address");
                    end
                    owned = 1;
                    pending_tag = selection;
                    launches++;
                end
                if (vendor.dut.drdy && owned) begin
                    expect_valid = enabled && selection == pending_tag;
                    expect_data = {vendor.dut.drp_data[15:4], 4'b0};
                    expect_tag = pending_tag;
                    owned = 0;
                    responses++;
                end
                previous_den = vendor.dut.den;
            end
            #1;
            if (valid !== expect_valid || (valid &&
                (sample !== expect_data || tag !== expect_tag || previous_valid || $isunknown(sample)))) begin
                $fatal(1, "Vendor response valid=%b/%b data=%h/%h tag=%0d/%0d",
                       valid, expect_valid, sample, expect_data, tag, expect_tag);
            end
            if (valid) begin
                delivered[tag]++;
                // Allow two 12-bit codes of model rounding about half-scale 0x800
                // and quarter-scale 0x400; the low four output bits remain zero.
                if (tag == 3 && (sample < 16'h7fe0 || sample > 16'h8020)) begin
                    $fatal(1, "Vendor half-scale VP/VN model sample=%h", sample);
                end
                if (tag == 16 && (sample < 16'h3fe0 || sample > 16'h4020)) begin
                    $fatal(1, "Vendor quarter-scale VAUX0 model sample=%h", sample);
                end
            end
            previous_valid = valid;
        end

        initial begin
            int disabled_eocs;
            #203;
            n_rst = 1;
            repeat (3000) begin
                @(negedge clk);
            end
            disabled_eocs = eocs;
            if (disabled_eocs < 5 || launches != 0) begin
                $fatal(1, "Continuous scan must run while delivery is disabled");
            end
            enabled = 1;
            for (int channel_id = 0; channel_id < 17; channel_id++) begin
                if (channel_id inside {0, 1, 2, 3, 6, 16}) begin
                    @(negedge clk);
                    selection = 5'(channel_id);
                    wait (delivered[channel_id] >= 3);
                end
            end
            @(negedge clk);
            enabled = 0;
            repeat (3000) begin
                @(negedge clk);
            end
            // Calibration occupies the sequence but the vendor model suppresses its
            // EOC. Require every measurement channel and allow a calibration EOC.
            // Measurement bits are 0, 1, 2, 3, 6 and 16; calibration is bit 8.
            if ((seen & 32'h0001004f) != 32'h0001004f ||
                (seen & ~32'h0001014f) != 0 || eocs <= disabled_eocs || responses < 18) begin
                $fatal(1, "Vendor scan membership/progress seen=%h EOCs=%0d responses=%0d", seen, eocs, responses);
            end

            done = 1'b1;
        end

        initial begin
            #2000000;
            if (!done) begin
                $fatal(1, "Vendor XADC timeout");
            end
        end
