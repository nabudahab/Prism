// A pin model drives EOC, channel, read data and JTAG busy for each divider. Check
// filtering, conversion tags, cancellation and asynchronous reset.
// Run: make sim source/platform/nexys_video/adc/component.toml BENCH=nexys_video_adc_tb
module nexys_video_adc_digital_trial #(
    parameter int unsigned ADC_CLOCK_DIVIDER = 4
) (
    output logic done
);
    logic clk = 0;
    logic n_rst = 1;
    logic enabled = 0;
    logic [4:0] selection = 3;
    logic vauxp0 = 0;
    logic vauxn0 = 0;
    logic [15:0] sample;
    logic [4:0] tag;
    logic valid;
    int cycles;
    int deliveries;
    logic [15:0] last_sample = 0;
    logic [4:0] last_tag = 0;

    nexys_video_adc #(.ADC_CLOCK_DIVIDER(ADC_CLOCK_DIVIDER)) dut (
        .clk(clk),
        .n_rst(n_rst),
        .vp(1'b0),
        .vn(1'b0),
        .vauxp0(vauxp0),
        .vauxn0(vauxn0),
        .adc_enable(enabled),
        .adc_channel_select(selection),
        .adc_sample(sample),
        .adc_sample_channel(tag),
        .adc_sample_valid(valid)
    );

    initial begin
        forever begin
            #5 clk = !clk;
        end
    end

    task automatic cycle(
        input bit eoc,
        input bit [4:0] channel_id,
        input bit ready = 0,
        input bit [15:0] data = 0,
        input bit jtag_busy = 0,
        input bit launch = 0,
        input bit deliver = 0,
        input bit [15:0] expected_data = 0,
        input bit [4:0] expected_tag = 0
    );
        int previous_launches;
        @(negedge clk);
        dut.xadc.model_eoc = eoc;
        dut.xadc.model_channel = channel_id;
        dut.xadc.model_ready = ready;
        dut.xadc.model_data = data;
        dut.xadc.model_jtag_busy = jtag_busy;
        previous_launches = dut.xadc.launches;
        #1;
        if (dut.xadc.VAUXP !== {15'b0, vauxp0} || dut.xadc.VAUXN !== {15'b0, vauxn0}) begin
            $fatal(1, "VAUX0 positive/negative pins must reach primitive bit 0 only");
        end
        if (dut.xadc.DEN !== launch || (launch && dut.xadc.DADDR !== {2'b0, channel_id})) begin
            $fatal(1, "cycle=%0d DEN=%b/%b DADDR=%h channel=%0d", cycles,
                   dut.xadc.DEN, launch, dut.xadc.DADDR, channel_id);
        end
        @(posedge clk);
        #1;
        cycles++;
        if (deliver) begin
            last_sample = expected_data;
            last_tag = expected_tag;
            deliveries++;
        end
        if (valid !== deliver || sample !== last_sample || tag !== last_tag ||
            dut.xadc.launches != previous_launches + int'(launch)) begin
            $fatal(1, "cycle=%0d valid=%b/%b data=%h/%h tag=%0d/%0d launches=%0d/%0d",
                   cycles, valid, deliver, sample, last_sample, tag, last_tag,
                   dut.xadc.launches, previous_launches + int'(launch));
        end
        if (launch && dut.xadc.last_address !== {2'b0, channel_id}) begin
            $fatal(1, "DRP address at launch");
        end
    endtask

    task automatic reset_dut();
        @(negedge clk);
        #2 n_rst = 0;
        last_sample = 0;
        last_tag = 0;
        #1;
        if (valid !== 0 || sample !== 0 || tag !== 0 || dut.xadc.DEN !== 0 || dut.xadc.RESET !== 1) begin
            $fatal(1, "Asynchronous reset must discard an in-flight result");
        end
        repeat (2) begin
            @(posedge clk);
        end
        @(negedge clk);
        dut.xadc.model_eoc = 0;
        dut.xadc.model_ready = 0;
        dut.xadc.model_jtag_busy = 0;
        n_rst = 1;
    endtask

    task automatic release_result();
        cycle(1, selection, 1, 16'hffff);
        cycle(1, selection, 1, 16'h0000);
        cycle(1, selection); // DRDY low releases ownership at this edge.
        cycle(0, selection);
    endtask

    initial begin
        done = 1'b0;
        reset_dut();
        if (dut.xadc.INIT_42 !== {8'(ADC_CLOCK_DIVIDER), 8'h00}) begin
            $fatal(1, "Divider must occupy INIT_42[15:8]");
        end
        cycle(1, 3);
        enabled = 1;
        // All four digital pin combinations check independent polarity and bit
        // placement. Voltage behavior belongs to the vendor/model or hardware.
        for (int pins = 0; pins < 4; pins++) begin
            vauxp0 = 1'(pins);
            vauxn0 = 1'(pins >> 1);
            cycle(0, 3);
        end
        vauxp0 = 0;
        vauxn0 = 0;
        // Calibration and all unsupported channels are filtered even if selected.
        for (int channel_id = 0; channel_id < 32; channel_id++) begin
            if (!(channel_id inside {0, 1, 2, 3, 6, 16})) begin
                selection = 5'(channel_id);
                cycle(1, 5'(channel_id));
            end
        end
        selection = 3;
        cycle(1, 0); // A supported EOC for another selection is ignored.
        cycle(0, 3);
        cycle(1, 3, 0, 0, 1); // JTAG owns the DRP.
        cycle(1, 3, 1); // Idle DRDY high blocks a launch.
        cycle(0, 3);
        cycle(1, 3, 0, 0, 0, 1);
        for (int delay_cycle = 0; delay_cycle < 17; delay_cycle++) begin
            cycle(1, 6, 0, 16'(delay_cycle * 137));
        end
        cycle(1, 2, 1, 16'habcf, 0, 0, 1, 16'habc0, 3);
        release_result();
        // Each channel runs multiple DRP latencies. CHANNEL and DO move while
        // outstanding; only the launch tag and DRDY-qualified DO are delivered.
        for (int channel_id = 0; channel_id < 17; channel_id++) begin
            if (channel_id inside {0, 1, 2, 3, 6, 16}) begin
                selection = 5'(channel_id);
                for (int latency = 1; latency <= 16; latency++) begin
                    bit [15:0] result;
                    result = 16'(channel_id * 8191 + latency * 97);
                    cycle(1, selection, 0, 16'hffff, 0, 1);
                    for (int wait_cycle = 1; wait_cycle < latency; wait_cycle++) begin
                        cycle(1, 5'((channel_id + wait_cycle) % 32), 0, ~result);
                    end
                    cycle(1, 8, 1, result, 0, 0, 1, result & 16'hfff0, selection);
                    release_result();
                end
            end
        end
        selection = 16;
        cycle(1, 0); // The fifth channel bit distinguishes VAUX0 from temperature.
        cycle(1, 16, 0, 0, 0, 1);
        selection = 0;
        cycle(1, 0);
        selection = 16;
        cycle(0, 16, 1, 16'h400f); // Reselecting VAUX0 cannot revive the cancelled read.
        release_result();
        selection = 3;
        cycle(1, 3, 0, 0, 0, 1);
        enabled = 0;
        cycle(0, 3);
        enabled = 1;
        cycle(0, 3, 1, 16'h1234); // Returning ENABLE cannot revive cancellation.
        release_result();
        cycle(1, 3, 0, 0, 0, 1);
        selection = 6;
        cycle(1, 6);
        selection = 3;
        cycle(0, 3, 1, 16'h2345);
        release_result();
        cycle(1, 3, 0, 0, 0, 1);
        selection = 6;
        cycle(1, 6, 1, 16'h3456); // Selection changes on the completion edge.
        selection = 3;
        release_result();
        cycle(1, 3, 0, 0, 0, 1);
        enabled = 0;
        cycle(0, 3, 1, 16'h4567);
        enabled = 1;
        release_result();
        // JTAGBUSY arriving after launch leaves the owned response usable.
        cycle(1, 3, 0, 0, 0, 1);
        cycle(1, 3, 1, 16'h789f, 1, 0, 1, 16'h7890, 3);
        release_result();
        cycle(1, 3, 0, 0, 0, 1);
        reset_dut();
        cycle(1, 3, 1, 16'hffff); // A response after reset has no owner.
        cycle(0, 3);
        cycle(1, 3, 0, 0, 0, 1);
        // Missing DRDY holds ownership regardless of further EOCs.
        repeat (100) begin
            cycle(1, 3, 0, 16'hdead);
        end
        reset_dut();
        cycle(1, 3, 0, 0, 0, 1);
        cycle(0, 0, 1, 16'hffff, 0, 0, 1, 16'hfff0, 3);
        reset_dut(); // Reset also discards WAIT_RELEASE state.
        cycle(1, 3, 0, 0, 0, 1);
        cycle(0, 3, 1, 16'h000f, 0, 0, 1, 16'h0000, 3);
        release_result();

        $display("divider %0d: cycles=%0d deliveries=%0d", ADC_CLOCK_DIVIDER, cycles, deliveries);
        done = 1'b1;
    end

    initial begin
        #100000;
        if (!done) begin
            $fatal(1, "Adapter bench timeout");
        end
    end
endmodule
