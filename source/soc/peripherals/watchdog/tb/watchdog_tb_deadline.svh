// A watchdog at each base receives directed and seeded MMIO traffic. An edge-counting
// model checks responses, IRQ and reset requests.
// Run: make sim source/soc/peripherals/watchdog/component.toml BENCH=watchdog_tb
module watchdog_trial #(
    parameter logic [31:0] BASE_ADDRESS = 32'h40060000,
    parameter logic [31:0] SEED = 32'h19a4c2d7
) (
    output bit done
);
    localparam int CONTROL = 0;
    localparam int TIMEOUT = 4;
    localparam int PRETIMEOUT = 8;
    localparam int COUNT = 12;
    localparam int FEED = 16;
    localparam int STATUS = 20;
    localparam int IRQ_ENABLE = 24;
    localparam int IRQ_PENDING = 28;
    localparam int RESET_CAUSE = 32;
    localparam logic [31:0] FEED_KEY = 32'h51f15eed; // FEED.KEY acceptance value

    mmio_if host();
    logic board_n_rst = 1;
    bit watchdog_cause;
    logic reset_request;
    logic irq;
    wire [31:0] exempt_unused;

    if (BASE_ADDRESS == 32'h40060000) begin : default_base
        watchdog dut(host, reset_request, irq, board_n_rst, 1'b0, exempt_unused);
    end
    else begin : relocated_base
        watchdog #(.BASE_ADDRESS(BASE_ADDRESS)) dut(host, reset_request, irq, board_n_rst, 1'b0, exempt_unused);
    end

    bit active;
    bit reset_enabled;
    bit request_pending;
    bit expired;
    bit warned;
    logic [31:0] timeout_ticks;
    logic [31:0] pretimeout_ticks;
    logic [1:0] enables;
    logic [1:0] pending;
    longint unsigned edges;
    longint unsigned deadline; // absolute edge, independent of the DUT countdown
    int checks;
    int completions;
    int rejected;
    int feeds;
    int warnings;
    int expiries;
    logic [31:0] random_state;
    string phase;

    function automatic logic [31:0] model_count();
        if (active) begin
            return 32'(deadline - edges);
        end
        return 32'b0;
    endfunction

    function automatic logic [31:0] model_read(input int offset);
        case (offset)
            CONTROL: begin
                return {30'b0, reset_enabled, active};
            end

            TIMEOUT: begin
                return timeout_ticks;
            end

            PRETIMEOUT: begin
                return pretimeout_ticks;
            end

            COUNT: begin
                return model_count();
            end

            STATUS: begin
                return {30'b0, expired, active};
            end

            IRQ_ENABLE: begin
                return {30'b0, enables};
            end

            IRQ_PENDING: begin
                return {30'b0, pending};
            end

            RESET_CAUSE: begin
                return {31'b0, watchdog_cause};
            end

            default: begin
                return 32'b0;
            end
        endcase
    endfunction

    function automatic logic [31:0] merge_bytes(
        input logic [31:0] old_value,
        input logic [31:0] value,
        input logic [3:0] mask
    );
        logic [31:0] result;
        result = old_value;
        for (int byte_index = 0; byte_index < 4; byte_index++) begin
            if (mask[byte_index]) begin
                result[8*byte_index +: 8] = value[8*byte_index +: 8];
            end
        end
        return result;
    endfunction

    // Decode the host's byte address in a wider integer so distant addresses
    // cannot become aliases through truncated subtraction or register indices.
    task automatic expected_response(
        output bit error,
        output logic [63:0] data,
        output int offset,
        output logic [3:0] mask,
        output logic [31:0] value
    );
        longint unsigned address;
        bit high_word;
        high_word = host.byte_enable[7:4] != 0;
        address = {32'b0, host.address} + (high_word ? 64'd4 : 64'd0);
        mask = high_word ? host.byte_enable[7:4] : host.byte_enable[3:0];
        value = high_word ? host.write_data[63:32] : host.write_data[31:0];
        offset = int'(address - {32'b0, BASE_ADDRESS});
        error = host.address % 8 != 0 || host.byte_enable == 0 ||
            (high_word && host.byte_enable[3:0] != 0) ||
            address < {32'b0, BASE_ADDRESS} || address >= {32'b0, BASE_ADDRESS} + 40;
        if (!error && host.write) begin
            case (offset)
                CONTROL: begin
                    error = mask[0] && value[0] &&
                        ((expired && (reset_enabled || value[1])) || pretimeout_ticks >= timeout_ticks);
                end

                TIMEOUT: begin
                    error = active || merge_bytes(timeout_ticks, value, mask) == 0;
                end

                PRETIMEOUT: begin
                    error = active;
                end

                COUNT, STATUS: begin
                    error = 1;
                end

                FEED: begin
                    error = (!active && !expired) ||
                        (expired && (reset_enabled || pretimeout_ticks >= timeout_ticks)) ||
                        mask != 4'hf || value !== FEED_KEY;
                end

                default: begin
                end
            endcase
        end
        data = 64'b0;
        if (!error) begin
            if (high_word) begin
                data[63:32] = model_read(offset);
            end
            else begin
                data[31:0] = model_read(offset);
            end
        end
    endtask

    task automatic model_reset();
        active = 0;
        reset_enabled = 0;
        expired = 0;
        warned = 0;
        timeout_ticks = 1;
        pretimeout_ticks = 0;
        enables = 0;
        pending = 0;
        deadline = 0;
    endtask

    task automatic model_edge(input bit complete, input bit error, input int offset,
        input logic [3:0] mask, input logic [31:0] value);
        bit reload;
        bit stop;
        bit resets_on_expiry;
        resets_on_expiry = reset_enabled;
        reload = 0;
        stop = 0;
        edges++;
        if (!host.n_rst) begin
            model_reset();
        end
        else begin
            if (complete && host.write && !error) begin
                completions++;
                case (offset)
                    CONTROL: begin
                        if (mask[0]) begin
                            reset_enabled = value[1];
                            if (value[0]) begin
                                reload = !active;
                            end
                            else begin
                                stop = 1;
                            end
                        end
                    end

                    TIMEOUT: begin
                        timeout_ticks = merge_bytes(timeout_ticks, value, mask);
                    end

                    PRETIMEOUT: begin
                        pretimeout_ticks = merge_bytes(pretimeout_ticks, value, mask);
                    end

                    FEED: begin
                        reload = 1;
                        feeds++;
                    end

                    IRQ_ENABLE: begin
                        if (mask[0]) begin
                            enables = value[1:0];
                        end
                    end

                    IRQ_PENDING: begin
                        if (mask[0]) begin
                            pending = pending & ~value[1:0];
                        end
                    end

                    RESET_CAUSE: begin
                        if (mask[0] && value[0]) begin
                            watchdog_cause = 0;
                        end
                    end

                    default: begin
                    end
                endcase
            end
            else if (complete && error) begin
                rejected++;
            end

            if (stop) begin
                active = 0;
            end
            else if (reload) begin
                expired = 0;
                active = 1;
                warned = 0;
                deadline = edges + {32'b0, timeout_ticks};
            end
            else if (active) begin
                if (edges == deadline) begin
                    active = 0;
                    expired = 1;
                    if (resets_on_expiry) begin
                        watchdog_cause = 1;
                        request_pending = 1;
                    end
                    pending[1] = 1;
                    expiries++;
                end
                else if (!warned && pretimeout_ticks != 0 &&
                    deadline - edges == {32'b0, pretimeout_ticks}) begin
                    warned = 1;
                    pending[0] = 1;
                    warnings++;
                end
            end
        end
    endtask

    task automatic check_outputs();
        checks++;
        if (reset_request !== request_pending ||
            irq !== ((enables & pending) != 0)) begin
            $fatal(1, "%s edge=%0d: outputs reset=%b irq=%b expected expired=%b enables=%b pending=%b",
                phase, edges, reset_request, irq, expired, enables, pending);
        end
    endtask

    // Idle response fields have no meaning under mmio_if.vh. Register values
    // are checked by completed reads in the directed and seeded sequences.
    task automatic run_inspection();
        host.valid = 0;
        #1;
        check_outputs();
    endtask

    task automatic run_beat(input bit valid, input bit write,
        input logic [31:0] address, input logic [7:0] byte_enable,
        input logic [63:0] data, input bit inspect);
        bit complete;
        bit response_seen;
        bit expected_error;
        logic [63:0] expected_data;
        int offset;
        int waits;
        logic [3:0] mask;
        logic [31:0] value;
        host.clk = 0;
        host.valid = valid;
        host.write = write;
        host.address = address;
        host.byte_enable = byte_enable;
        host.write_data = data;
        waits = 0;
        response_seen = 0;
        do begin
            #2;
            expected_response(expected_error, expected_data, offset, mask, value);
            check_outputs();
            complete = host.valid && host.ready;
            if (complete && host.n_rst) begin
                checks++;
                if (host.error !== expected_error ||
                    ((!write || expected_error) && host.read_data !== expected_data)) begin
                    $fatal(1, "%s edge=%0d: write=%b addr=%08x lanes=%02x got=%016x error=%b expected=%016x error=%b",
                        phase, edges, write, address, byte_enable,
                        host.read_data, host.error, expected_data, expected_error);
                end
                response_seen = 1;
            end
            host.clk = 1;
            model_edge(complete, expected_error, offset, mask, value);
            #2;
            check_outputs();
            host.clk = 0;
            waits++;
            if (waits > 32) begin
                $fatal(1, "%s: MMIO fixture makes no progress", phase);
            end
        end while (valid && host.n_rst && !response_seen);
        host.valid = 0;
        if (inspect) begin
            run_inspection();
        end
    endtask

    // The stimulus reaches run_beat and run_inspection only through this server
    // process. Verilator compiles each timed initial block once per trial
    // instance and inlines every task call, so direct calls would repeat both
    // bodies at every call site in all four trials.
    bit call_pending; // set by beat or inspect_state; the server clears it on return
    bit call_inspection; // output check instead of a beat
    bit call_valid;
    bit call_write;
    logic [31:0] call_address;
    logic [7:0] call_byte_enable;
    logic [63:0] call_data;
    bit call_inspect;

    initial begin
        forever begin
            wait (call_pending);
            if (call_inspection) begin
                run_inspection();
            end
            else begin
                run_beat(call_valid, call_write, call_address, call_byte_enable, call_data, call_inspect);
            end
            call_pending = 0;
        end
    end

    task automatic inspect_state();
        call_inspection = 1;
        call_pending = 1;
        wait (!call_pending);
    endtask

    task automatic beat(input bit valid, input bit write,
        input logic [31:0] address, input logic [7:0] byte_enable,
        input logic [63:0] data, input bit inspect = 1);
        call_inspection = 0;
        call_valid = valid;
        call_write = write;
        call_address = address;
        call_byte_enable = byte_enable;
        call_data = data;
        call_inspect = inspect;
        call_pending = 1;
        wait (!call_pending);
    endtask

    task automatic access_word(input bit write, input int offset,
        input logic [31:0] value = 0, input logic [3:0] mask = 4'hf,
        input bit valid = 1, input bit inspect = 1);
        logic [7:0] beat_mask;
        logic [63:0] beat_data;
        beat_mask = 0;
        beat_data = 0;
        if (offset % 8 == 0) begin
            beat_mask[3:0] = mask;
            beat_data[31:0] = value;
        end
        else begin
            beat_mask[7:4] = mask;
            beat_data[63:32] = value;
        end
        beat(valid, write, BASE_ADDRESS + 32'(offset & ~7), beat_mask, beat_data, inspect);
    endtask

    task automatic idle(input int cycles = 1);
        repeat (cycles) begin
            beat(0, 0, BASE_ADDRESS, 8'h0f, 0);
        end
    endtask

    task automatic reset_dut(input bit collide = 0, input bit board_reset = 1);
        host.clk = 0;
        host.valid = collide;
        host.write = 1;
        host.address = BASE_ADDRESS;
        host.byte_enable = 8'h0f;
        host.write_data = 1;
        host.n_rst = 0;
        if (board_reset) begin
            board_n_rst = 0;
            watchdog_cause = 0;
            request_pending = 0;
        end
        model_reset();
        #2;
        check_outputs();
        inspect_state();
        // Present enable on a reset edge, then remove valid before release.
        beat(collide, 1, BASE_ADDRESS, 8'h0f, 1);
        host.valid = 0;
        board_n_rst = 1;
        host.n_rst = 1;
        #2;
        inspect_state();
    endtask

    task automatic configure(input logic [31:0] timeout_value,
        input logic [31:0] pretimeout_value = 0, input logic [1:0] irq_mask = 0);
        reset_dut();
        access_word(1, TIMEOUT, timeout_value);
        access_word(1, PRETIMEOUT, pretimeout_value);
        access_word(1, IRQ_ENABLE, {30'b0, irq_mask});
        access_word(1, CONTROL, 3);
    endtask

    function automatic logic [31:0] random_word();
        // Xorshift32 uses shifts 13, 17 and 5.
        random_state ^= random_state << 13;
        random_state ^= random_state >> 17;
        random_state ^= random_state << 5;
        return random_state;
    endfunction

    initial begin : stimulus
        logic [31:0] value;
        logic [31:0] unknown_key;
        logic [31:0] choice;
        logic [7:0] mask;
        logic [63:0] data;
        int reg_offset;
        host.clk = 0;
        host.n_rst = 1;
        host.valid = 0;
        host.write = 0;
        host.address = BASE_ADDRESS;
        host.byte_enable = 0;
        host.write_data = 0;
        edges = 0;
        checks = 0;
        completions = 0;
        rejected = 0;
        feeds = 0;
        warnings = 0;
        expiries = 0;
        if (SEED == 0) begin
            $fatal(1, "SEED must be nonzero; xorshift32 keeps zero at zero");
        end
        random_state = SEED;
        phase = "reset and lane geometry";
        #1;
        reset_dut(1);

        // Exhaust the masks in both beat halves while disabled. Full 64-bit,
        // mixed-word and empty requests must reject without changing state.
        for (int beat_index = 0; beat_index < 4; beat_index++) begin
            for (int lane_mask = 0; lane_mask < 256; lane_mask++) begin
                beat(1, 0, BASE_ADDRESS + 32'(beat_index * 8), 8'(lane_mask), 0);
                beat(1, 1, BASE_ADDRESS + 32'(beat_index * 8), 8'(lane_mask), 0);
            end
        end

        phase = "address isolation";
        for (int delta = 1; delta < 8; delta++) begin
            beat(1, 1, BASE_ADDRESS + 32'(delta), 8'h0f, 1);
            beat(1, 0, BASE_ADDRESS + 32'(delta), 8'hf0, 0);
        end
        beat(1, 1, BASE_ADDRESS - 8, 8'h0f, 1);
        beat(1, 0, BASE_ADDRESS - 8, 8'hf0, 0);
        beat(1, 1, BASE_ADDRESS + 40, 8'h0f, 1);
        beat(1, 0, BASE_ADDRESS + 40, 8'hf0, 0);
        beat(1, 1, BASE_ADDRESS + 4096, 8'h0f, 1);
        beat(1, 1, BASE_ADDRESS ^ 32'h80000000, 8'h0f, 1);
        beat(1, 1, 32'hfffffff8, 8'hf0, 64'h0000000100000000);
        beat(1, 1, 32'h00000000, 8'h0f, 1);

        phase = "byte merge and configuration validation";
        reset_dut();
        access_word(1, TIMEOUT, 0);
        access_word(1, TIMEOUT, 32'h12345678);
        access_word(1, TIMEOUT, 32'haabbccdd, 4'b0101);
        access_word(1, TIMEOUT, 32'hfedcba98, 4'b1010);
        access_word(1, PRETIMEOUT, 32'h11223344);
        access_word(1, PRETIMEOUT, 32'hfedcba98, 4'b0101);
        access_word(1, PRETIMEOUT, 32'haabbccdd, 4'b1010);
        access_word(1, TIMEOUT, 1);
        access_word(1, CONTROL, 1);
        access_word(1, PRETIMEOUT, 1);
        access_word(1, CONTROL, 1);
        access_word(1, PRETIMEOUT, 0);
        access_word(1, TIMEOUT, 32'h00000100);
        access_word(1, TIMEOUT, 0, 4'b0010);
        access_word(1, TIMEOUT, 32'hffffffff);
        access_word(1, PRETIMEOUT, 32'hfffffffe);
        access_word(1, CONTROL, 1);
        idle();
        // Nonzero words expose whole-register data even with byte 0 excluded.
        for (int word_index = 0; word_index < 9; word_index++) begin
            for (int lane_mask = 1; lane_mask < 16; lane_mask++) begin
                access_word(0, word_index * 4, 0, 4'(lane_mask));
            end
        end
        access_word(0, COUNT, 0, 4'b1000);
        access_word(1, TIMEOUT, 12);
        access_word(1, PRETIMEOUT, 0);
        access_word(1, CONTROL, 0);
        access_word(1, TIMEOUT, 1);
        access_word(1, PRETIMEOUT, 0);
        access_word(1, CONTROL, 1);
        idle();
        idle(3);

        phase = "valid gating and consecutive completions";
        reset_dut();
        access_word(1, TIMEOUT, 7, 4'hf, 0);
        access_word(1, CONTROL, 1, 4'hf, 0);
        access_word(1, FEED, FEED_KEY);
        access_word(1, TIMEOUT, 9, 4'hf, 1, 0);
        access_word(1, PRETIMEOUT, 4, 4'hf, 1, 0);
        access_word(1, IRQ_ENABLE, 3, 4'hf, 1, 0);
        access_word(1, CONTROL, 1, 4'hf, 1, 0);
        access_word(1, FEED, FEED_KEY, 4'hf, 1, 0);
        access_word(1, FEED, FEED_KEY, 4'hf, 1, 0);
        access_word(0, COUNT, 0, 4'hf, 1, 0);
        access_word(1, CONTROL, 1, 4'hf, 1, 0);
        access_word(0, COUNT, 0, 4'hf, 1, 0);
        inspect_state();
        access_word(1, FEED, FEED_KEY, 4'hf, 0);
        access_word(1, CONTROL, 0, 4'hf, 0);
        access_word(1, IRQ_PENDING, 3, 4'hf, 0);
        idle(8);

        phase = "feed and disable deadline priority";
        configure(3, 2, 3);
        access_word(1, FEED, FEED_KEY);
        idle();
        access_word(1, IRQ_PENDING, 1);
        access_word(1, FEED, FEED_KEY);
        idle(2);
        access_word(1, FEED, FEED_KEY);
        idle(2);
        access_word(1, CONTROL, 0);
        idle(2);
        access_word(1, CONTROL, 1);
        idle(3);
        configure(1);
        access_word(1, FEED, FEED_KEY);
        access_word(1, CONTROL, 0);
        access_word(1, CONTROL, 1);
        access_word(1, FEED, FEED_KEY ^ 1);
        configure(1);
        access_word(1, FEED, FEED_KEY, 4'b0111);
        configure(1);
        beat(1, 1, BASE_ADDRESS + FEED, 8'hff, {32'b0, FEED_KEY});
        configure(1);
        access_word(1, CONTROL, 1);

        phase = "failed feeds and ignored high bytes";
        configure(24, 3, 3);
        access_word(1, FEED, FEED_KEY ^ 1);
        // A correct lower half with a wrong upper half is still a wrong key.
        access_word(1, FEED, {~FEED_KEY[31:16], FEED_KEY[15:0]});
        access_word(1, FEED, FEED_KEY ^ 32'h80000000);
        for (int lane_mask = 0; lane_mask < 15; lane_mask++) begin
            access_word(1, FEED, FEED_KEY, 4'(lane_mask));
        end
        access_word(1, CONTROL, 0, 4'b1000);
        access_word(1, IRQ_ENABLE, 0, 4'b1000);
        access_word(1, IRQ_PENDING, 3, 4'b1000);
        access_word(1, FEED, FEED_KEY);
        idle(24);
        access_word(1, FEED, FEED_KEY);
        access_word(1, CONTROL, 1);

        phase = "pending capture masks and event over W1C";
        configure(4, 3);
        access_word(1, IRQ_PENDING, 1);
        access_word(1, IRQ_ENABLE, 1);
        access_word(1, FEED, FEED_KEY);
        access_word(1, CONTROL, 0);
        access_word(1, CONTROL, 1);
        access_word(1, IRQ_PENDING, 1);
        access_word(1, IRQ_PENDING, 1);
        idle();
        access_word(1, IRQ_PENDING, 2);
        access_word(1, IRQ_ENABLE, 2);
        access_word(1, IRQ_PENDING, 0);
        access_word(1, IRQ_PENDING, 2, 4'b1000);
        access_word(1, IRQ_PENDING, 2);
        access_word(1, IRQ_ENABLE, 3);
        idle(3);
        configure(3, 2);
        access_word(1, IRQ_ENABLE, 1);
        access_word(1, IRQ_ENABLE, 0);
        access_word(1, IRQ_ENABLE, 2);

        // The warning compares all 32 bits of the remaining count: 65539 - 1 and
        // PRETIMEOUT 2 share their low half, but the warning is 65536 ticks away.
        phase = "wide timeout warns at full-width threshold";
        configure(65539, 2, 1);
        idle(8);
        access_word(0, COUNT);
        access_word(0, IRQ_PENDING);
        assert (active && !warned && pending == 0 && !irq) else begin
            $fatal(1, "Wide TIMEOUT warned early");
        end
        access_word(1, CONTROL, 0);

        phase = "interrupt-only rearm preserves pending until W1C";
        reset_dut();
        access_word(1, TIMEOUT, 4);
        access_word(1, IRQ_ENABLE, 2);
        access_word(1, CONTROL, 1);
        idle(4);
        assert (expired && !active && pending == 2 && irq && !reset_request) else begin
            $fatal(1, "First interrupt-only expiry missing");
        end
        access_word(1, CONTROL, 1);
        assert (!expired && active && model_count() > 0 && pending == 2 && irq) else begin
            $fatal(1, "ENABLE rearm lost pending or failed to restart");
        end
        access_word(1, IRQ_PENDING, 2);
        idle(3);
        assert (expired && pending == 2 && irq && !reset_request) else begin
            $fatal(1, "Re-enabled watchdog failed to expire again");
        end
        // Every key bit participates: each single-bit error is rejected.
        for (int key_bit = 0; key_bit < 32; key_bit++) begin
            access_word(1, FEED, FEED_KEY ^ (32'h1 << key_bit));
        end
        access_word(1, FEED, FEED_KEY, 4'b0111);
        access_word(1, CONTROL, 3);
        assert (expired && !active && pending == 2) else begin
            $fatal(1, "Rejected rearm changed expired state");
        end
        access_word(1, IRQ_PENDING, 2);
        access_word(1, FEED, FEED_KEY);
        assert (!expired && active && model_count() > 0 && pending == 0 && !irq) else begin
            $fatal(1, "FEED rearm failed after handling expiry");
        end
        idle(4);
        assert (expired && pending == 2 && irq && !reset_request) else begin
            $fatal(1, "Fed watchdog failed to expire again");
        end
        access_word(1, FEED, FEED_KEY);
        assert (!expired && active && pending == 2 && irq) else begin
            $fatal(1, "FEED rearm cleared unhandled pending");
        end
        access_word(1, CONTROL, 0);
        access_word(1, PRETIMEOUT, 4);
        access_word(1, CONTROL, 1);
        assert (!active) else begin
            $fatal(1, "ENABLE accepted invalid thresholds during rearm");
        end
        configure(3, 2);
        idle(3);

        phase = "sticky expiry and software writes";
        access_word(1, CONTROL, 1, 4'b1000);
        access_word(1, CONTROL, 0);
        access_word(1, TIMEOUT, 19);
        access_word(1, PRETIMEOUT, 7);
        access_word(1, CONTROL, 1);
        access_word(1, FEED, FEED_KEY);
        access_word(1, STATUS, 0);
        access_word(1, COUNT, 32'hffffffff);
        access_word(1, IRQ_PENDING, 3);
        access_word(1, IRQ_ENABLE, 0);
        idle(5);
        reset_dut(1);

        phase = "asynchronous reset and stopped clock";
        configure(5, 4, 3);
        idle();
        // Wall-clock time with clk held low cannot consume watchdog ticks.
        #100;
        inspect_state();
        host.clk = 1;
        model_edge(0, 0, 0, 0, 0);
        #2;
        check_outputs();
        // A stopped-high clock likewise preserves state; reset still acts.
        #100;
        inspect_state();
        host.n_rst = 0;
        model_reset();
        #2;
        inspect_state();
        host.clk = 0;
        host.n_rst = 1;
        #2;
        inspect_state();
        configure(1, 0, 2);
        idle();
        host.n_rst = 0;
        model_reset();
        #2;
        inspect_state();
        host.n_rst = 1;
        #2;
        inspect_state();

        if ($test$plusargs("FOUR_STATE")) begin
            phase = "unknown feed key at expiry";
            // Every other key bit matches, so an optimistic comparison would
            // reload on the deadline instead of reporting error and expiry.
            for (int key_bit = 0; key_bit < 32; key_bit++) begin
                configure(1, 0, 2);
                unknown_key = FEED_KEY;
                unknown_key[key_bit] = 1'bx;
                access_word(1, FEED, unknown_key);
                configure(1, 0, 2);
                unknown_key = FEED_KEY;
                unknown_key[key_bit] = 1'bz;
                access_word(1, FEED, unknown_key);
            end
        end

        phase = "cause retention and W1C priority";
        configure(1);
        access_word(1, RESET_CAUSE, 1); // expiry wins simultaneous cause W1C
        reset_dut(0, 0);
        access_word(0, RESET_CAUSE);
        access_word(1, RESET_CAUSE, 1, 4'b0010); // byte 0 owns W1C
        access_word(1, RESET_CAUSE, 0);
        access_word(1, RESET_CAUSE, 1);
        configure(1);
        idle();
        reset_dut();
        access_word(0, RESET_CAUSE);

        phase = "seeded adversarial MMIO";
        // Each 64-choice episode starts with 2..26 ticks and warning 0 or 1.
        for (int trial = 0; trial < 12000; trial++) begin
            choice = random_word();
            value = random_word();
            if (trial % 64 == 0) begin
                configure(2 + value % 25, (value >> 8) % 2, 2'(value >> 16));
            end
            else begin
                case (choice % 12)
                    0, 1, 2: begin
                        reg_offset = int'((choice >> 8) % 9) * 4;
                        access_word(0, reg_offset, 0, 4'(value));
                    end

                    3: begin
                        access_word(1, FEED, FEED_KEY, 4'hf, choice[8]);
                    end

                    4: begin
                        access_word(1, FEED, value, 4'(choice >> 8));
                    end

                    5: begin
                        access_word(1, CONTROL, value, 4'(choice >> 8), choice[12]);
                    end

                    6: begin
                        access_word(1, IRQ_PENDING, value, 4'(choice >> 8));
                    end

                    7: begin
                        access_word(1, IRQ_ENABLE, value, 4'(choice >> 8));
                    end

                    8: begin
                        access_word(1, TIMEOUT, value % 32, 4'(choice >> 8));
                    end

                    9: begin
                        access_word(1, PRETIMEOUT, value % 32, 4'(choice >> 8));
                    end

                    10: begin
                        mask = 8'(choice >> 8);
                        data = {value, value ^ FEED_KEY};
                        beat(choice[18], choice[19], BASE_ADDRESS + ((choice >> 20) % 80), mask, data);
                    end

                    default: begin
                        idle();
                    end
                endcase
            end
        end
        if (feeds < 10 || warnings < 10 || expiries < 10 || rejected < 1000) begin
            $fatal(1, "Insufficient stimulus: feeds=%0d warnings=%0d expiries=%0d rejected=%0d",
                feeds, warnings, expiries, rejected);
        end
        $display("TRIAL watchdog base=%08x seed=%08x checks=%0d edges=%0d writes=%0d rejected=%0d feeds=%0d warnings=%0d expiries=%0d",
            BASE_ADDRESS, SEED, checks, edges, completions,
            rejected, feeds, warnings, expiries);
        done = 1;
    end
endmodule
