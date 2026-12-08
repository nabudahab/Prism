`include "mmio_if.vh"

// Holds one tagged ADC sample on mmio_if.vh. BASE_ADDRESS is eight-byte aligned;
// full address-minus-base decoding selects this 24-byte register window.
// bus.clk clocks both MMIO and sample inputs; bus.n_rst is asynchronous, active
// low. Present adc_sample and adc_sample_channel with adc_sample_valid at a
// rising bus.clk edge; each such edge offers one sample, without backpressure.
// A sample is captured only while ENABLE is set and its tag equals
// CHANNEL.SELECT. adc_enable and adc_channel_select control the producer.
// adc_enable and irq (a masked level) are held low during reset.
// sample_request is a DMA request level (dma.sv) in the bus.clk domain: high
// while SAMPLE holds an unread sample, so a paced DMA read of SAMPLE with
// byte 0 enabled consumes exactly one sample.
//
// Offset  Name         Access  Fields and side effects
// 0x00    CONTROL      RW      ENABLE[0], reset 0.
// 0x04    CHANNEL      RW      SELECT[4:0], reset 3; IDs 0, 1, 2, 3, 6, 16
//                              (XADC temperature, VCCINT, VCCAUX, VP/VN,
//                              VCCBRAM, VAUX0).
// 0x08    STATUS       RO      SAMPLE_VALID[0], OVERRUN[1], ENABLED[2].
// 0x0C    SAMPLE       RO      DATA[15:0], CHANNEL[20:16], VALID[31]. Byte-0
//                              reads consume; empty reads return 0 immediately.
// 0x10    IRQ_ENABLE   RW      SAMPLE_VALID[0], OVERRUN[1], reset 0.
// 0x14    IRQ_PENDING  RO/W1C  SAMPLE_VALID[0] discards the held sample;
//                              OVERRUN[1] clears the dropped-sample flag.
//
// Registers use one 32-bit half of the 64-bit MMIO beat. Byte 0 gates every
// software effect; SAMPLE reads without byte 0 peek. Reserved bits read zero and
// writes ignore them. Empty/mixed-word masks, misaligned/out-of-range addresses, RO
// writes and byte-0 writes selecting unsupported channels complete with error
// and zero read data, without a bus effect. Every access completes immediately.
// Changing ENABLE or SELECT flushes the slot and OVERRUN, suppresses arrival on
// that edge and preserves IRQ_ENABLE. Same-value writes preserve sample state.
module adc #(
    parameter logic [31:0] BASE_ADDRESS = 32'h40070000
) (
    mmio_if.device bus,
    input logic [15:0] adc_sample,
    input logic [4:0] adc_sample_channel,
    input logic adc_sample_valid,
    output logic adc_enable,
    output logic [4:0] adc_channel_select,
    output logic irq,
    output logic sample_request // SAMPLE holds an unread sample
);
    logic enabled;
    logic [4:0] selected_channel;
    logic [15:0] sample_data;
    logic [4:0] sample_channel;
    logic sample_valid; // unread slot occupied
    logic overrun; // incoming matching sample dropped while occupied
    logic [1:0] irq_enable;
    logic [1:0] irq_pending;

    logic upper; // selected 32-bit half of the MMIO beat
    logic [3:0] lanes; // byte enables relative to that word
    logic [31:0] offset;
    logic [31:0] index;
    logic [31:0] write_data;
    logic [31:0] read_data;
    logic valid_lanes;
    logic known_register;
    logic read_only;
    logic supported_channel;
    logic legal;
    logic write_complete;
    logic read_complete;
    logic control_write;
    logic channel_write;
    logic configuration_change;
    logic consume; // successful byte-0 SAMPLE read or SAMPLE_VALID W1C
    logic [1:0] acknowledge;
    logic capture;

    // IDs of the XADC producer's scan: temperature, VCCINT, VCCAUX, VP/VN,
    // VCCBRAM and VAUX0. Changing the set requires matching the producer filter
    // and both manifests (docs/adc.md).
    function automatic logic channel_supported(input logic [4:0] channel);
        case (channel)
            5'd0, 5'd1, 5'd2, 5'd3, 5'd6, 5'd16: begin
                channel_supported = 1'b1;
            end

            default: begin
                channel_supported = 1'b0;
            end
        endcase
    endfunction

    // Offset +4 shares the aligned beat address with offset +0. The selected
    // half contributes one word after subtracting the complete base address.
    assign upper = |bus.byte_enable[7:4];
    assign lanes = upper ? bus.byte_enable[7:4] : bus.byte_enable[3:0];
    assign valid_lanes = (|lanes) && !(upper && |bus.byte_enable[3:0]);
    assign offset = bus.address - BASE_ADDRESS;
    assign index = (offset >> 2) + {31'b0, upper};
    assign write_data = upper ? bus.write_data[63:32] : bus.write_data[31:0];
    assign supported_channel = channel_supported(write_data[4:0]);

    // Reads expose pre-completion state. SAMPLE packs its tag and data only
    // while occupied, so consuming the last sample makes subsequent reads zero.
    always_comb begin
        known_register = 1'b1;
        read_only = 1'b0;
        read_data = 32'b0;
        case (index)
            32'd0: begin
                read_data = {31'b0, enabled};
            end

            32'd1: begin
                read_data = {27'b0, selected_channel};
            end

            32'd2: begin
                read_data = {29'b0, enabled, overrun, sample_valid};
                read_only = 1'b1;
            end

            32'd3: begin
                if (sample_valid) begin
                    read_data = {1'b1, 10'b0, sample_channel, sample_data};
                end
                read_only = 1'b1;
            end

            32'd4: begin
                read_data = {30'b0, irq_enable};
            end

            32'd5: begin
                read_data = {30'b0, irq_pending};
            end

            default: begin
                known_register = 1'b0;
            end
        endcase
    end

    // Gate both read and write completion with legality. An error suppresses
    // software effects while independent sample arrivals remain eligible.
    assign legal = bus.address[2:0] == 3'b0 && BASE_ADDRESS[2:0] == 3'b0 &&
                   valid_lanes && known_register && !(bus.write && read_only) &&
                   !(bus.write && index == 32'd1 && lanes[0] && !supported_channel);
    assign bus.ready = 1'b1;
    assign bus.error = !legal;
    assign bus.read_data = !legal ? 64'b0 :
                           (upper ? {read_data, 32'b0} : {32'b0, read_data});
    assign write_complete = bus.valid && bus.write && legal;
    assign read_complete = bus.valid && !bus.write && legal;
    assign control_write = write_complete && index == 32'd0 && lanes[0];
    assign channel_write = write_complete && index == 32'd1 && lanes[0];
    assign configuration_change = (control_write && write_data[0] != enabled) ||
                                  (channel_write && write_data[4:0] != selected_channel);
    assign acknowledge = write_complete && index == 32'd5 && lanes[0] ?
                         write_data[1:0] : 2'b0;
    assign consume = (read_complete && index == 32'd3 && lanes[0]) || acknowledge[0];
    assign capture = enabled && adc_sample_valid && adc_sample_channel == selected_channel;
    // Pending reads the slot/loss flags regardless of IRQ_ENABLE. The mask only
    // qualifies the external level and can change on a capture edge.
    assign irq_pending = {overrun, sample_valid};
    assign adc_enable = enabled;
    assign adc_channel_select = selected_channel;
    assign irq = |(irq_pending & irq_enable);
    assign sample_request = sample_valid;

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            enabled <= 1'b0;
            selected_channel <= 5'd3; // XADC dedicated VP/VN channel
            sample_data <= 16'b0;
            sample_channel <= 5'b0;
            sample_valid <= 1'b0;
            overrun <= 1'b0;
            irq_enable <= 2'b0;
        end
        else begin
            if (control_write) begin
                enabled <= write_data[0];
            end
            if (channel_write) begin
                selected_channel <= write_data[4:0];
            end
            if (write_complete && index == 32'd4 && lanes[0]) begin
                irq_enable <= write_data[1:0];
            end

            // A configuration change suppresses a same-edge capture.
            // IRQ_ENABLE lies outside this flush and survives it.
            if (configuration_change) begin
                sample_data <= 16'b0;
                sample_channel <= 5'b0;
                sample_valid <= 1'b0;
                overrun <= 1'b0;
            end
            else begin
                // Consumption/discard frees the slot before capture. A sample
                // arriving on that edge remains valid for the next reader.
                if (consume) begin
                    sample_valid <= 1'b0;
                end
                if (acknowledge[1]) begin
                    overrun <= 1'b0;
                end
                // Keep unread data and drop the incoming sample on overflow.
                // Setting OVERRUN here wins its simultaneous software W1C.
                if (capture) begin
                    if (sample_valid && !consume) begin
                        overrun <= 1'b1;
                    end
                    else begin
                        sample_data <= adc_sample;
                        sample_channel <= adc_sample_channel;
                        sample_valid <= 1'b1;
                    end
                end
            end
        end
    end
endmodule
