`include "mmio_if.vh"

// Two independent ADC/MMIO fixtures inject tagged digital samples and compare
// every completion against a software register model. Directed races, every
// byte mask, every channel ID and seeded random traffic check error isolation,
// slot ownership, interrupt masking, the DMA sample request level and
// asynchronous reset.
// Samples are synthetic; analog conversion and system routing are outside this bench.
// Run: make sim source/soc/peripherals/adc/component.toml BENCH=adc_tb
module adc_trial #(
    parameter logic [31:0] BASE_ADDRESS = 32'h40070000
) (
    output logic done
);
    mmio_if bus();
    logic [15:0] sample;
    logic [4:0] tag;
    logic offered;
    logic enabled;
    logic [4:0] selection;
    logic irq;
    logic sample_request;
    bit model_enabled;
    bit [4:0] model_selection;
    bit occupied;
    bit lost;
    bit [15:0] held;
    bit [4:0] held_tag;
    bit [1:0] mask;
    int cycles;
    int captures;
    int overruns;
    int replacements;
    int flushes;
    int errors;
    bit [31:0] random_state = BASE_ADDRESS ^ 32'h6d2b79f5;

    adc #(.BASE_ADDRESS(BASE_ADDRESS)) dut (
        .bus(bus),
        .adc_sample(sample),
        .adc_sample_channel(tag),
        .adc_sample_valid(offered),
        .adc_enable(enabled),
        .adc_channel_select(selection),
        .irq(irq),
        .sample_request(sample_request)
    );

    initial begin
        bus.clk = 0;
        forever begin
            #5 bus.clk = !bus.clk;
        end
    end

    function automatic bit supported(input bit [4:0] channel_id);
        return channel_id inside {0, 1, 2, 3, 6, 16};
    endfunction

    // Xorshift32 uses shifts 13/17/5 and a base-dependent nonzero seed so both
    // fixtures reproduce their traffic independently of simulator scheduling.
    function automatic bit [31:0] random_word();
        random_state ^= random_state << 13;
        random_state ^= random_state >> 17;
        random_state ^= random_state << 5;
        return random_state;
    endfunction

    function automatic bit [31:0] register_value(input int number);
        case (number)
            0: begin
                return {31'b0, model_enabled};
            end

            1: begin
                return {27'b0, model_selection};
            end

            2: begin
                return {29'b0, model_enabled, lost, occupied};
            end

            3: begin
                return occupied ? {1'b1, 10'b0, held_tag, held} : 32'b0;
            end

            4: begin
                return {30'b0, mask};
            end

            5: begin
                return {30'b0, lost, occupied};
            end

            default: begin
                return 0;
            end
        endcase
    endfunction

    task automatic check_outputs();
        if (enabled !== model_enabled || selection !== model_selection ||
            irq !== (|(mask & {lost, occupied})) || sample_request !== occupied) begin
            $fatal(1, "base=%h cycle=%0d outputs enable=%b/%b select=%0d/%0d irq=%b mask=%b flags=%b request=%b",
                   BASE_ADDRESS, cycles, enabled, model_enabled, selection,
                   model_selection, irq, mask, {lost, occupied}, sample_request);
        end
    endtask

    // Read data describes the slot before the completion edge. The model then
    // applies software operations and the independently offered sample.
    task automatic beat(
        input bit valid,
        input bit write,
        input bit [31:0] address,
        input bit [7:0] byte_enable,
        input bit [63:0] data,
        input bit incoming = 0,
        input bit [15:0] value = 0,
        input bit [4:0] channel_id = 3
    );
        bit [31:0] relative;
        bit [31:0] word_data;
        bit [63:0] expected_read;
        bit [3:0] local_mask;
        bit bad;
        bit freed;
        bit changed;
        bit arrival;
        bit was_occupied;
        int number;
        int half;
        @(negedge bus.clk);
        bus.valid = valid;
        bus.write = write;
        bus.address = address;
        bus.byte_enable = byte_enable;
        bus.write_data = data;
        offered = incoming;
        sample = value;
        tag = channel_id;
        relative = address - BASE_ADDRESS;
        half = byte_enable[7:4] != 0 ? 1 : 0;
        local_mask = half == 1 ? byte_enable[7:4] : byte_enable[3:0];
        number = int'(relative / 4) + half;
        word_data = half == 1 ? data[63:32] : data[31:0];
        bad = address % 8 != 0 || relative >= 24 || byte_enable == 0 ||
              (byte_enable[7:4] != 0 && byte_enable[3:0] != 0) ||
              number < 0 || number > 5 ||
              (write && (number == 2 || number == 3)) ||
              (write && number == 1 && local_mask[0] && !supported(word_data[4:0]));
        expected_read = bad ? 64'b0 : {32'b0, register_value(number)} << (32 * half);
        #1;
        if (bus.ready !== 1 || (valid && (bus.error !== bad || bus.read_data !== expected_read))) begin
            $fatal(1, "base=%h cycle=%0d addr=%h be=%h write=%b ready=%b error=%b/%b read=%h/%h",
                   BASE_ADDRESS, cycles, address, byte_enable, write, bus.ready,
                   bus.error, bad, bus.read_data, expected_read);
        end
        freed = 0;
        changed = 0;
        arrival = model_enabled && incoming && channel_id == model_selection;
        was_occupied = occupied;
        if (valid && !bad) begin
            if (!write && number == 3 && local_mask[0]) begin
                freed = 1;
            end
            if (write && local_mask[0]) begin
                case (number)
                    0: begin
                        changed = model_enabled != word_data[0];
                        model_enabled = word_data[0];
                    end

                    1: begin
                        changed = model_selection != word_data[4:0];
                        model_selection = word_data[4:0];
                    end

                    4: begin
                        mask = word_data[1:0];
                    end

                    5: begin
                        freed = word_data[0];
                        if (word_data[1]) begin
                            lost = 0;
                        end
                    end

                    default: begin
                    end
                endcase
            end
        end
        if (changed) begin
            occupied = 0;
            lost = 0;
            flushes++;
        end
        else begin
            if (freed) begin
                occupied = 0;
            end
            if (arrival) begin
                if (occupied) begin
                    lost = 1;
                    overruns++;
                end
                else begin
                    occupied = 1;
                    held = value;
                    held_tag = channel_id;
                    captures++;
                    if (freed && was_occupied) begin
                        replacements++;
                    end
                end
            end
        end
        if (valid && bad) begin
            errors++;
        end
        @(posedge bus.clk);
        #1;
        cycles++;
        check_outputs();
        bus.valid = 0;
        offered = 0;
    endtask

    task automatic access_word(
        input bit write,
        input int number,
        input bit [31:0] data = 0,
        input bit [3:0] lanes = 4'hf,
        input bit incoming = 0,
        input bit [15:0] value = 0,
        input bit [4:0] channel_id = 3
    );
        beat(1, write, BASE_ADDRESS + 32'((number / 2) * 8),
             {4'b0, lanes} << (4 * (number % 2)),
             {32'b0, data} << (32 * (number % 2)), incoming, value, channel_id);
    endtask

    task automatic observe();
        for (int number = 0; number < 6; number++) begin
            access_word(0, number, 0, 4'h2);
        end
    endtask

    task automatic reset_dut();
        @(negedge bus.clk);
        bus.valid = 0;
        offered = 1;
        #2 bus.n_rst = 0;
        model_enabled = 0;
        model_selection = 3;
        occupied = 0;
        lost = 0;
        mask = 0;
        #1;
        check_outputs();
        repeat (2) begin
            @(posedge bus.clk);
        end
        @(negedge bus.clk);
        offered = 0;
        bus.n_rst = 1;
        observe();
    endtask

    initial begin
        done = 0;
        bus.n_rst = 1;
        bus.valid = 0;
        bus.write = 0;
        bus.address = BASE_ADDRESS;
        bus.byte_enable = 1;
        bus.write_data = 0;
        sample = 0;
        tag = 3;
        offered = 0;
        reset_dut();
        access_word(0, 3); // Empty SAMPLE completes immediately.
        beat(0, 1, BASE_ADDRESS, 1, 1, 1, 16'h1111, 3);
        observe();
        access_word(1, 0, 1, 1, 1, 16'h1111, 3);
        access_word(0, 3); // Enabling suppresses the coincident sample.
        access_word(1, 4, 3);
        beat(0, 0, BASE_ADDRESS, 1, 0, 1, 16'h1234, 3);
        observe(); // Sample arrives before software requests it.
        access_word(0, 3, 0, 2);
        access_word(0, 3, 0, 1, 1, 16'h5678, 3);
        observe(); // The read returns 1234; 5678 owns the slot afterward.
        access_word(1, 5, 1, 1, 1, 16'h9abc, 3);
        observe();
        access_word(1, 5, 2, 1, 1, 16'hdead, 3);
        observe(); // Overflow wins the simultaneous OVERRUN W1C.
        access_word(1, 5, 3, 1, 1, 16'hbeef, 3);
        observe(); // Discard frees the slot and clears the loss flag.
        access_word(1, 0, 32'hffff_ffff, 1, 1, 16'h2222, 3);
        access_word(1, 1, 32'hffff_ffe3);
        observe(); // Same effective ENABLE and SELECT preserve unread state.
        access_word(1, 1, 6, 1, 1, 16'h3333, 3);
        observe();
        access_word(1, 0, 0, 1, 1, 16'h4444, 6);
        observe();
        access_word(1, 0, 1);
        access_word(1, 1, 31, 2); // Unsupported SELECT is ignored without byte 0.
        observe();
        access_word(1, 4, 0);
        beat(0, 0, BASE_ADDRESS, 1, 0, 1, 16'h6789, 6);
        access_word(1, 4, 1, 1, 1, 16'h789a, 6);
        observe(); // Masking and capture/overrun update the level on the same edge.
        access_word(1, 4, 2);
        access_word(0, 3);
        observe(); // Consuming the sample preserves the enabled overrun source.
        access_word(1, 5, 2);
        access_word(1, 1, 16);
        beat(0, 0, BASE_ADDRESS, 1, 0, 1, 16'h4000, 16);
        observe(); // VAUX0 owns the complete five-bit channel tag, including bit 4.
        beat(0, 0, BASE_ADDRESS, 1, 0, 1, 16'hffff, 0);
        observe(); // Channel 0 must not alias channel 16.
        access_word(0, 3);
        access_word(1, 1, 0);
        beat(0, 0, BASE_ADDRESS, 1, 0, 1, 16'h4000, 16);
        observe();
        for (int channel_id = 0; channel_id < 32; channel_id++) begin
            access_word(1, 1, 32'(channel_id));
            beat(0, 0, BASE_ADDRESS, 1, 0, 1, 16'(channel_id + 100), 5'(channel_id));
            observe();
            access_word(0, 3);
        end
        // Every raw byte mask covers both words, mixed masks and the empty mask.
        for (int number = 0; number < 6; number++) begin
            for (int lanes = 0; lanes < 256; lanes++) begin
                // Give every mask a populated slot and enabled IRQs so an
                // accidental read/write side effect remains observable.
                access_word(1, 0, 1);
                access_word(1, 1, 3);
                access_word(1, 4, 3);
                access_word(1, 5, 3);
                beat(0, 0, BASE_ADDRESS, 1, 0, 1, 16'(lanes + number * 256), 3);
                beat(1, 0, BASE_ADDRESS + 32'((number / 2) * 8), 8'(lanes), 0);
                beat(1, 1, BASE_ADDRESS + 32'((number / 2) * 8), 8'(lanes), 64'h0000_0006_0000_0001);
                observe();
            end
        end
        access_word(1, 0, 1);
        access_word(1, 1, 3);
        for (int delta = -16; delta < 64; delta++) begin
            if (delta < 0 || delta >= 24 || delta % 8 != 0) begin
                beat(1, 1, BASE_ADDRESS + 32'(delta), 1, 0, 1, 16'h5555, 3);
                beat(1, 0, BASE_ADDRESS + 32'(delta), 8'hf0, 0);
            end
        end
        beat(1, 1, BASE_ADDRESS ^ 32'h80000000, 1, 0);
        beat(1, 0, BASE_ADDRESS + 32'h10000000, 1, 0);
        observe();
        reset_dut();
        // Seeded traffic combines legal operations with arrivals and malformed beats.
        for (int trial = 0; trial < 10000; trial++) begin
            bit [31:0] random_value;
            bit [31:0] address;
            bit [7:0] lanes;
            bit [63:0] data;
            random_value = random_word();
            address = BASE_ADDRESS + {27'b0, random_value[4:3], 3'b0};
            lanes = random_value[5] ? 8'h0f : 8'hf0;
            if (random_value[8:6] == 0) begin
                address += {29'b0, random_value[11:9]};
                lanes = random_value[19:12];
            end
            data = {random_word(), random_word()};
            if (random_value[6]) begin
                data = {27'b0, random_value[4:0], 27'b0, random_value[4:0]};
            end
            beat(random_value[9:7] != 0, random_value[10], address, lanes, data,
                 random_value[11], random_value[31:16],
                 random_value[12] ? model_selection : random_value[17:13]);
            if (trial % 32 == 0) begin
                observe();
            end
            if (trial % 997 == 996) begin
                reset_dut();
            end
        end
        observe();
        if (captures < 20 || overruns < 10 || replacements < 2 || flushes < 10 || errors < 1000) begin
            $fatal(1, "Insufficient event coverage");
        end
        $display("adc base=%h: cycles=%0d captures=%0d overruns=%0d replacements=%0d flushes=%0d errors=%0d",
                 BASE_ADDRESS, cycles, captures, overruns, replacements, flushes, errors);
        done = 1;
    end
endmodule

// Each register host runs the same sample and IRQ checks at its default or relocated base.
// Run: make sim source/soc/peripherals/adc/component.toml BENCH=adc_tb
module adc_tb;
    // Base trials, one adc_trial each.
    localparam logic [31:0] BASES [2] = '{
        // default_base: the register fixture checks sample delivery, status and IRQ at the
        // default base.
        32'h40070000,
        // relocated_base: the same sample and MMIO checks run at 0x41234560, exercising an
        // eight-byte-aligned relocated window.
        32'h41234560
    };
    wire [1:0] done;

    for (genvar base_index = 0; base_index < 2; base_index++) begin : bases
        adc_trial #(.BASE_ADDRESS(BASES[base_index])) trial(.done(done[base_index]));
    end

    initial begin
        wait (&done);
        $display("PASS: adc_tb default_base and relocated_base");
        $finish;
    end
    initial begin
        #1000000;
        $fatal(1, "ADC bench timeout");
    end
endmodule
