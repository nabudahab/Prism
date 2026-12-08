// Drive single and quad TX, RX and dummy phases with 1-1-4 and 1-4-4 flash models. Check
// segment boundaries, bus ownership and returned data, and register writes that
// meet a busy DATA frame or segment: STATUS, W1C, HOLD, DIVIDER, CONFIG and held DATA.
// Run: make sim source/soc/peripherals/spi/component.toml BENCH=spi_tb

        logic done = 1'b0;
        localparam int TX = 0;
        localparam int RX = 1;
        localparam int DUMMY = 2;
        localparam int LEGACY = 3; // DATA uses the separate MISO input

        logic clk = 0;
        logic n_rst = 0;
        always #5 clk = !clk;
        mmio_if bus();
        logic miso = 0;
        logic mosi;
        logic sck;
        logic cs_n;
        logic irq;
        logic tx_request;
        logic rx_request;
        wire [3:0] dq;
        wire [3:0] dq_in;
        logic [3:0] dq_out;
        logic [3:0] dq_oe;
        logic [3:0] flash_out = 0;
        logic [3:0] flash_oe = 0;
        bit checking = 0;
        bit started = 0;
        bit expected_quad;
        int expected_direction;
        int expected_cycles;
        int rising_edges;
        int falling_edges;
        int starts = 0;
        int transfers = 0;
        logic [31:0] expected_tx;
        logic [31:0] expected_rx;
        logic [31:0] model_divider = 2;
        logic [31:0] reload_divider;
        logic [31:0] expected_half_period;
        bit model_hold = 0;
        time last_edge;

        typedef enum {FLASH_COMMAND, FLASH_ADDRESS, FLASH_DUMMY, FLASH_DATA} flash_state_t;
        flash_state_t flash_state;
        bit flash_enabled = 0;
        bit flash_open = 0;
        bit flash_quad_address;
        logic [7:0] flash_command;
        logic [23:0] flash_address;
        int flash_phase_cycles;
        int flash_dummy_cycles;
        int flash_nibbles;
        int flash_transactions = 0;

        assign segments.bus.clk = clk;
        assign segments.bus.n_rst = n_rst;
        spi dut (
            .bus(bus), .miso(miso), .mosi(mosi), .sck(sck), .cs_n(cs_n), .irq(irq),
            .qspi_dq_in(dq_in), .qspi_dq_out(dq_out), .qspi_dq_oe(dq_oe),
            .tx_request(tx_request), .rx_request(rx_request)
        );

        // A segment holds BUSY, so neither DATA request is high during it.
        always @(negedge clk) begin
            if (n_rst) begin
                assert (tx_request === !dut.busy && rx_request === (dut.rx_valid && !dut.busy))
                else begin
                    $fatal(1, "SPI DMA request levels during segments tx=%b rx=%b", tx_request, rx_request);
                end
            end
        end
        // Each enabled controller lane drives dq; dq_in reads the resolved lines.
        for (genvar lane = 0; lane < 4; lane++) begin : controller_pads
            assign dq[lane] = dq_oe[lane] ? dq_out[lane] : 1'bz;
        end
        assign dq_in = dq;
        for (genvar lane = 0; lane < 4; lane++) begin : flash_pads
            assign dq[lane] = flash_oe[lane] ? flash_out[lane] : 1'bz;
        end

        function automatic logic [31:0] merge_bytes(input logic [31:0] before_value,
            input logic [31:0] value, input logic [3:0] lanes);
            logic [31:0] result;
            result = before_value;
            for (int b = 0; b < 4; b++) begin
                if (lanes[b]) begin
                    result[8*b +: 8] = value[8*b +: 8];
                end
            end
            return result;
        endfunction

        function automatic logic [31:0] payload_mask(input int bits_count);
            return bits_count >= 32 ? 32'hffffffff : (32'd1 << bits_count) - 1;
        endfunction

        function automatic logic [31:0] flash_word(input logic [23:0] address);
            return {8'h96, address} ^ 32'ha5c3906e;
        endfunction

        // The model remembers the divider before this edge's register write. An
        // SCK reload on that same edge uses that value; the next reload sees the write.
        always @(posedge clk) begin : accepted_requests
            logic upper;
            logic [3:0] lanes;
            logic [31:0] value;
            logic [31:0] offset;
            logic [31:0] merged;
            reload_divider = model_divider;
            if (!n_rst) begin
                model_divider = 2;
                model_hold = 0;
            end
            else if (segments.bus.valid && segments.bus.ready && !segments.bus.error && segments.bus.write) begin
                upper = |segments.bus.byte_enable[7:4];
                lanes = upper ? segments.bus.byte_enable[7:4] : segments.bus.byte_enable[3:0];
                value = upper ? segments.bus.write_data[63:32] : segments.bus.write_data[31:0];
                offset = segments.bus.address - TEST_BASE + (upper ? 32'd4 : 32'd0);
                if ((offset == 0 || offset == 48) && lanes[0] && (offset == 0 || value[0])) begin
                    assert(checking && !started)
                    else begin
                        $fatal(1, "Unexpected or duplicate transfer start");
                    end
                    starts++;
                    started = 1;
                    last_edge = $time;
                    expected_half_period = model_divider;
                end
                if (offset == 8) begin
                    merged = merge_bytes(model_divider, value, lanes);
                    model_divider = merged == 0 ? 1 : merged;
                end
                if (offset == 12 && lanes[0]) begin
                    model_hold = value[0];
                end
            end
        end

        always @(negedge clk) begin
            #1;
            assert((dq_oe & flash_oe) == 0)
            else begin
                $fatal(1, "Master/flash bus contention, enables %x/%x", dq_oe, flash_oe);
            end
            if (n_rst) begin
                assert(cs_n == !(model_hold || (started && falling_edges < expected_cycles)))
                else begin
                    $fatal(1, "CS does not follow transfer/HOLD");
                end
                if (!started || falling_edges == expected_cycles) begin
                    assert(!sck && dq_oe == 0)
                    else begin
                        $fatal(1, "Idle clock or output enable");
                    end
                end
            end
        end

        always @(posedge sck) begin : sample_edge
            int shift;
            logic [3:0] expected_enable;
            if (n_rst) begin
                assert(checking && started && !cs_n && rising_edges < expected_cycles)
                else begin
                    $fatal(1, "Unexpected rising SCK/CS");
                end
                assert($time - last_edge == 10 * time'(expected_half_period))
                else begin
                    $fatal(1, "Rising half-period %0t, expected %0d clocks", $time-last_edge, expected_half_period);
                end
                expected_enable = (expected_direction == TX || expected_direction == LEGACY) ?
                    (expected_quad ? 4'hf : 4'h1) : 4'h0;
                assert(dq_oe == expected_enable && (dq_oe & flash_oe) == 0)
                else begin
                    $fatal(1, "Wrong lane enables/turnaround");
                end
                if (expected_direction == TX || expected_direction == LEGACY) begin
                    shift = (expected_cycles - 1 - rising_edges) * (expected_quad ? 4 : 1);
                    if (expected_quad) begin
                        assert(dq === 4'(expected_tx >> shift))
                        else begin
                            $fatal(1, "Quad TX nibble %0d", rising_edges);
                        end
                    end
                    else begin
                        assert(dq[0] === expected_tx[shift] && mosi === expected_tx[shift])
                        else begin
                            $fatal(1, "Single TX bit %0d", rising_edges);
                        end
                    end
                end
                rising_edges++;
                last_edge = $time;
                expected_half_period = reload_divider;
            end
        end

        // Devices change receive data on falling SCK, giving a full half-period
        // before the master's next rising-edge sample.
        task automatic drive_reply;
            int shift;
            shift = (expected_cycles - 1 - rising_edges) * (expected_quad ? 4 : 1);
            if (expected_direction == RX && rising_edges < expected_cycles) begin
                flash_oe = expected_quad ? 4'hf : 4'h2;
                flash_out = expected_quad ? 4'(expected_rx >> shift) : {2'b0, expected_rx[shift], 1'b0};
                miso = !expected_rx[shift];
            end
            if (expected_direction == LEGACY && rising_edges < expected_cycles) begin
                miso = expected_rx[shift];
            end
        endtask

        always @(negedge sck) begin
            if (n_rst) begin
                assert(checking && started && falling_edges < expected_cycles)
                else begin
                    $fatal(1, "Unexpected falling SCK");
                end
                assert($time - last_edge == 10 * time'(expected_half_period))
                else begin
                    $fatal(1, "Falling half-period");
                end
                falling_edges++;
                last_edge = $time;
                expected_half_period = reload_divider;
                if (!flash_enabled) begin
                    drive_reply();
                end
            end
        end

        always @(negedge cs_n) begin
            if (flash_enabled) begin
                flash_open = 1;
                flash_state = FLASH_COMMAND;
                flash_command = 0;
                flash_address = 0;
                flash_phase_cycles = 0;
                flash_nibbles = 0;
                flash_oe = 0;
            end
        end

        // Opcode and address recognition belong to this device model. The master
        // receives only segment width, direction, cycle count and payload.
        always @(posedge sck) begin
            if (n_rst && flash_enabled && flash_open) begin
                case (flash_state)
                    FLASH_COMMAND: begin
                        assert(dq_oe == 1)
                        else begin
                            $fatal(1, "Flash command lane direction");
                        end
                        flash_command = {flash_command[6:0], dq[0]};
                        flash_phase_cycles++;
                        if (flash_phase_cycles == 8) begin
                            assert(flash_command inside {8'h6b, 8'heb})
                            else begin
                                $fatal(1, "Flash opcode %x", flash_command);
                            end
                            flash_quad_address = flash_command == 8'heb;
                            flash_dummy_cycles = flash_quad_address ? 6 : 8;
                            flash_phase_cycles = 0;
                            flash_state = FLASH_ADDRESS;
                        end
                    end

                    FLASH_ADDRESS: begin
                        assert(dq_oe == (flash_quad_address ? 4'hf : 4'h1))
                        else begin
                            $fatal(1, "Flash address lane direction");
                        end
                        flash_address = flash_quad_address ? {flash_address[19:0], dq} : {flash_address[22:0], dq[0]};
                        flash_phase_cycles++;
                        if (flash_phase_cycles == (flash_quad_address ? 6 : 24)) begin
                            assert(flash_address == 24'h123456)
                            else begin
                                $fatal(1, "Flash address %x", flash_address);
                            end
                            flash_phase_cycles = 0;
                            flash_state = FLASH_DUMMY;
                        end
                    end

                    FLASH_DUMMY: begin
                        assert(dq_oe == 0 && flash_oe == 0)
                        else begin
                            $fatal(1, "Dummy phase drives data pads");
                        end
                        flash_phase_cycles++;
                        if (flash_phase_cycles == flash_dummy_cycles) begin
                            flash_state = FLASH_DATA;
                        end
                    end

                    FLASH_DATA: begin
                        assert(dq_oe == 0 && flash_oe == 4'hf && flash_nibbles < 16)
                        else begin
                            $fatal(1, "Flash receive direction/count");
                        end
                        flash_nibbles++;
                    end
                endcase
            end
        end

        always @(negedge sck) begin : flash_reply_edge
            logic [31:0] value;
            if (n_rst && flash_enabled && flash_open && flash_state == FLASH_DATA) begin
                value = flash_word(flash_address + 24'(4 * (flash_nibbles / 8)));
                flash_oe = 4'hf;
                flash_out = 4'(value >> (28 - 4 * (flash_nibbles % 8)));
            end
        end

        always @(posedge cs_n) begin
            if (flash_enabled && flash_open && n_rst) begin
                assert(flash_state == FLASH_DATA && flash_nibbles == 16)
                else begin
                    $fatal(1, "CS interrupted flash transaction");
                end
                flash_open = 0;
                flash_oe = 0;
                flash_transactions++;
            end
        end

        `define SPI_TRIAL_BUS segments.bus
        `include "spi_trial_access.svh"
        `undef SPI_TRIAL_BUS

        task automatic expect_register(input int offset, input logic [31:0] expected);
            logic [31:0] got;
            access(0, offset, 0, got);
            assert(got == expected)
            else begin
                $fatal(1, "Register %x = %x, expected %x", offset, got, expected);
            end
        endtask

        task automatic arm(input bit quad, input int direction, input int cycles,
            input logic [31:0] tx, input logic [31:0] rx);
            assert(!checking && !started && !sck && dq_oe == 0)
            else begin
                $fatal(1, "Wire model still active");
            end
            checking = 1;
            expected_quad = quad;
            expected_direction = direction;
            expected_cycles = cycles;
            expected_tx = tx;
            expected_rx = rx & payload_mask(cycles * (quad ? 4 : 1));
            rising_edges = 0;
            falling_edges = 0;
            if (!flash_enabled) begin
                flash_oe = 0;
                drive_reply();
            end
        endtask

        task automatic launch(input bit quad, input int direction, input int cycles,
            input logic [31:0] tx, input logic [31:0] rx);
            logic [31:0] ignored;
            access(1, 32, 32'(2 * direction + int'(quad)), ignored);
            access(1, 36, 32'(cycles), ignored);
            access(1, 40, tx, ignored);
            arm(quad, direction, cycles, tx, rx);
            access(1, 48, 1, ignored);
        endtask

        task automatic close_transfer;
            wait(falling_edges == expected_cycles);
            @(negedge clk);
            assert(rising_edges == expected_cycles && !sck && dq_oe == 0)
            else begin
                $fatal(1, "Edge count or completion output enables");
            end
            checking = 0;
            started = 0;
            transfers++;
            if (!flash_enabled) begin
                flash_oe = 0;
            end
        endtask

        task automatic collect_segment;
            logic [31:0] got;
            logic [31:0] expected;
            expected = expected_direction == RX ? expected_rx : 0;
            // A high-byte read waits for completion but preserves COMPLETE.
            access(0, 44, 0, got, 4'he);
            assert(got == expected)
            else begin
                $fatal(1, "Segment receive %x, expected %x", got, expected);
            end
            close_transfer();
            expect_register(52, 2);
            access(0, 44, 0, got);
            assert(got == expected)
            else begin
                $fatal(1, "Segment receive changed during acknowledge");
            end
            expect_register(52, 0);
        endtask

        task automatic complete_both;
            logic [31:0] ignored;
            access(1, 8, 1, ignored);
            access(1, 24, 8, ignored);
            arm(0, LEGACY, 8, 32'ha5, 32'h69);
            access(1, 0, 32'ha5, ignored);
            close_transfer();
            launch(1, RX, 2, 0, 32'hb7);
            close_transfer();
            expect_register(20, 3);
        endtask

        task automatic reset_device;
            @(negedge clk);
            checking = 0;
            started = 0;
            flash_oe = 0;
            segments.bus.valid = 0;
            n_rst = 0;
            #1;
            assert(cs_n && !sck && !irq && dq_oe == 0)
            else begin
                $fatal(1, "Asynchronous reset pins");
            end
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1;
            expect_register(0, 0);
            expect_register(4, 0);
            expect_register(8, 2);
            expect_register(12, 0);
            expect_register(16, 0);
            expect_register(20, 0);
            expect_register(24, 8);
            expect_register(32, 0);
            expect_register(36, 8);
            expect_register(40, 0);
            expect_register(44, 0);
            expect_register(48, 0);
            expect_register(52, 0);
            expect_register(56, 15);
        endtask

        initial begin : trials
            logic [31:0] got;
            logic [31:0] merged;
            logic [63:0] beat;
            logic [3:0] mask;
            logic [7:0] byte_mask;
            int saved_starts;
            int index;
            bit malformed;
            int dividers[3] = '{1, 2, 5}; // minimum, reset value, and a longer half-period
            int dummy_lengths[5] = '{1, 2, 255, 256, 65535}; // one clock, byte boundaries, maximum
            logic [3:0] w1c_masks[2] = '{4'h1, 4'hf}; // byte 0 alone, full word
            segments.bus.valid = 0;
            segments.bus.write = 0;
            segments.bus.address = 0;
            segments.bus.write_data = 0;
            segments.bus.byte_enable = 0;
            reset_device();

            // Partial reads return the full selected word, including low fields
            // when only a high byte is enabled; the unselected beat half is zero.
            for (int offset = 0; offset < 60; offset += 4) begin
                if (offset != 28) begin
                    access(0, offset, 0, merged);
                    for (int m = 1; m < 16; m++) begin
                        access(0, offset, 0, got, 4'(m));
                        assert(got == merged)
                        else begin
                            $fatal(1, "Partial register read offset=%x mask=%x", offset, m);
                        end
                    end
                end
            end

            // Every nonempty word mask exercises byte merges and byte-0 effects.
            for (int m = 1; m < 16; m++) begin
                mask = 4'(m);
                access(1, 8, 32'h11223344, got);
                access(1, 8, 32'ha5b6c7d8, got, mask);
                expect_register(8, merge_bytes(32'h11223344, 32'ha5b6c7d8, mask));
                access(1, 40, 32'h11223344, got);
                access(1, 40, 32'ha5b6c7d8, got, mask);
                expect_register(40, merge_bytes(32'h11223344, 32'ha5b6c7d8, mask));
                access(1, 36, 32'h1122, got);
                access(1, 36, 32'haabbccdd, got, mask);
                merged = merge_bytes(32'h1122, 32'haabbccdd, mask);
                expect_register(36, merged & 32'hffff);
                access(1, 32, 0, got);
                access(1, 32, 32'hfffffff5, got, mask);
                expect_register(32, mask[0] ? 5 : 0);
                access(1, 32, 6, got, mask, mask[0]);
                access(1, 32, 7, got, mask, mask[0]);
                expect_register(32, mask[0] ? 5 : 0);
                access(1, 24, 8, got);
                access(1, 24, 32'hfffffffa, got, mask);
                expect_register(24, mask[0] ? 10 : 8);
                access(1, 12, 0, got);
                access(1, 12, 32'hffffffff, got, mask);
                expect_register(12, mask[0] ? 1 : 0);
                access(1, 12, 0, got);
                access(1, 16, 0, got);
                access(1, 16, 32'hffffffff, got, mask);
                expect_register(16, mask[0] ? 3 : 0);
                access(1, 4, 32'hffffffff, got, mask);
                access(1, 44, 32'hffffffff, got, mask);
                access(1, 52, 32'hffffffff, got, mask);
                access(1, 56, 32'hffffffff, got, mask);
                expect_register(4, 0);
                expect_register(44, 0);
                expect_register(52, 0);
                expect_register(56, 15);
            end
            access(1, 8, 0, got);
            expect_register(8, 1);
            access(1, 16, 0, got);
            access(1, 32, 0, got);
            access(1, 36, 8, got);
            access(1, 40, 32'ha5, got);
            for (int m = 1; m < 16; m++) begin
                mask = 4'(m);
                saved_starts = starts;
                access(1, 48, 32'hfffffffe, got, mask);
                assert(starts == saved_starts)
                else begin
                    $fatal(1, "Command reserved bits started a segment");
                end
                if (mask[0]) begin
                    arm(0, TX, 8, 32'ha5, 0);
                end
                access(1, 48, 1, got, mask);
                if (mask[0]) begin
                    collect_segment();
                end
                else begin
                    assert(starts == saved_starts)
                    else begin
                        $fatal(1, "Command without byte 0 started a segment");
                    end
                end
            end

            // Each DATA mask either starts one ten-bit frame or preserves idle.
            // Missing byte 1 supplies zeros instead of stale high payload bits.
            access(1, 24, 10, got);
            access(1, 8, 2, got);
            for (int m = 1; m < 16; m++) begin
                mask = 4'(m);
                saved_starts = starts;
                if (mask[0]) begin
                    arm(0, LEGACY, 10, mask[1] ? 32'h3a5 : 32'ha5, 32'h2b7);
                end
                access(1, 0, 32'h3a5, got, mask);
                if (mask[0]) begin
                    access(0, 0, 0, got);
                    assert(got == 32'h2b7)
                    else begin
                        $fatal(1, "Partial DATA result");
                    end
                    close_transfer();
                    assert(starts == saved_starts + 1)
                    else begin
                        $fatal(1, "Partial DATA start count");
                    end
                end
                else begin
                    assert(starts == saved_starts)
                    else begin
                        $fatal(1, "DATA without byte 0 started a transfer");
                    end
                end
            end

            // Invalid masks/addresses carry all-one data to expose accidental
            // start, acknowledge or configuration writes through an alias.
            complete_both();
            access(1, 8, 7, got);
            access(1, 24, 10, got);
            access(1, 32, 1, got);
            access(1, 36, 8, got);
            access(1, 40, 32'h1234abcd, got);
            saved_starts = starts;
            for (int offset = 0; offset < 64; offset += 8) begin
                for (int m = 0; m < 256; m++) begin
                    byte_mask = 8'(m);
                    index = offset / 4 + ((m & 240) != 0 ? 1 : 0);
                    malformed = m == 0 || ((m & 15) != 0 && (m & 240) != 0) || index == 7 || index >= 15;
                    if (malformed) begin
                        raw_access(0, TEST_BASE + 32'(offset), '1, byte_mask, 1, beat);
                        raw_access(1, TEST_BASE + 32'(offset), '1, byte_mask, 1, beat);
                    end
                    for (int low = 1; low < 8; low++) begin
                        raw_access(0, TEST_BASE + 32'(offset + low), '1, byte_mask, 1, beat);
                        raw_access(1, TEST_BASE + 32'(offset + low), '1, byte_mask, 1, beat);
                    end
                end
            end
            assert(starts == saved_starts)
            else begin
                $fatal(1, "Rejected access started a transfer");
            end
            expect_register(8, 7);
            expect_register(12, 0);
            expect_register(16, 0);
            expect_register(24, 10);
            expect_register(32, 1);
            expect_register(36, 8);
            expect_register(40, 32'h1234abcd);
            access(0, 0, 0, got, 4'he);
            assert(got == 32'h69)
            else begin
                $fatal(1, "Rejected access changed legacy result");
            end
            access(0, 44, 0, got, 4'he);
            assert(got == 32'hb7)
            else begin
                $fatal(1, "Rejected access changed segment result");
            end
            expect_register(20, 3);
            assert(!irq)
            else begin
                $fatal(1, "Rejected access changed IRQ enable");
            end
            access(1, 20, 3, got);

            // All data lengths exercise alignment; HOLD spans width and direction
            // changes, and each completion releases the master's data-pad drivers.
            access(1, 12, 1, got);
            for (int quad = 0; quad < 2; quad++) begin
                for (int direction = TX; direction <= RX; direction++) begin
                    for (int length = 1; length <= (quad != 0 ? 8 : 32); length++) begin
                        foreach (dividers[d]) begin
                            access(1, 8, 32'(dividers[d]), got);
                            launch(1'(quad), direction, length, 32'hd3a569c7, 32'h8e1fb6a5 ^ 32'(length));
                            collect_segment();
                            assert(!cs_n)
                            else begin
                                $fatal(1, "HOLD lost between width/direction changes");
                            end
                        end
                    end
                end
            end
            access(1, 12, 0, got);
            access(1, 8, 1, got);
            for (int quad = 0; quad < 2; quad++) begin
                foreach (dummy_lengths[d]) begin
                    launch(1'(quad), DUMMY, dummy_lengths[d], '1, '1);
                    collect_segment();
                end
            end

            // LENGTH accepts a staging value, while START validates the complete
            // width/direction combination without clearing a prior completion.
            complete_both();
            for (int quad = 0; quad < 2; quad++) begin
                for (int direction = TX; direction <= DUMMY; direction++) begin
                    access(1, 32, 32'(2 * direction + quad), got);
                    access(1, 36, 0, got);
                    access(1, 48, 1, got, 4'hf, 1);
                    if (direction != DUMMY) begin
                        access(1, 36, quad != 0 ? 9 : 33, got);
                        access(1, 48, 1, got, 4'hf, 1);
                        access(1, 36, 65535, got);
                        access(1, 48, 1, got, 4'hf, 1);
                    end
                    expect_register(20, 3);
                    expect_register(44, 32'hb7);
                    // Restore segment completion for the next rejection trial.
                    launch(1, RX, 2, 0, 32'hb7);
                    close_transfer();
                end
            end
            access(1, 20, 3, got);

            // Every mask on each segment staging register errors while busy, even
            // when that mask would otherwise select only ignored upper bytes.
            access(1, 8, 50, got);
            launch(1, TX, 8, 32'hc53a96e1, 0);
            for (int offset = 32; offset <= 40; offset += 4) begin
                for (int m = 1; m < 16; m++) begin
                    access(1, offset, '1, got, 4'(m), 1);
                end
            end
            access(1, 48, 1, got, 4'h1, 1);
            access(1, 48, 0, got);
            access(1, 48, 1, got, 4'he);
            access(1, 44, '1, got);
            access(1, 4, '1, got);
            access(1, 52, '1, got);
            access(1, 56, '1, got);
            expect_register(52, 1);
            expect_register(32, 1);
            expect_register(36, 8);
            expect_register(40, 32'hc53a96e1);
            access(1, 24, 8, got);
            access(1, 12, 1, got);
            access(1, 12, 0, got);
            assert(!cs_n)
            else begin
                $fatal(1, "Clearing HOLD truncated a busy segment");
            end
            collect_segment();

            // The shared BUSY also rejects segment setup during a legacy frame.
            // Its captured payload and length survive every rejected lane mask.
            access(1, 8, 50, got);
            access(1, 24, 10, got);
            arm(0, LEGACY, 10, 32'h2a5, 32'h319);
            access(1, 0, 32'h2a5, got);
            for (int offset = 32; offset <= 40; offset += 4) begin
                for (int m = 1; m < 16; m++) begin
                    access(1, offset, '1, got, 4'(m), 1);
                end
            end
            access(1, 48, 1, got, 4'hf, 1);
            access(1, 24, 8, got);
            access(0, 0, 0, got);
            assert(got == 32'h319)
            else begin
                $fatal(1, "Busy segment writes corrupt a legacy frame");
            end
            close_transfer();
            expect_register(32, 1);
            expect_register(36, 8);
            expect_register(40, 32'hc53a96e1);

            // DIVIDER writes affect reloads, including a write on an SCK edge;
            // the current countdown and the coincident reload use their old values.
            access(1, 8, 7, got);
            launch(0, TX, 32, 32'ha59c36e1, 0);
            wait(rising_edges == 1);
            access(1, 8, 3, got);
            collect_segment();
            access(1, 8, 1, got);
            launch(0, TX, 32, 32'ha59c36e1, 0);
            wait(rising_edges == 1);
            access(1, 8, 5, got);
            collect_segment();

            // Every reload uses all 32 DIVIDER bits: 0x10003 truncated to its
            // low half-word would give three-clock half-periods after the first.
            access(1, 8, 32'h00010003, got);
            launch(1, DUMMY, 2, 0, 0);
            collect_segment();

            // Each acknowledgment affects its own event, across every word mask.
            for (int m = 1; m < 16; m++) begin
                complete_both();
                access(1, 16, 3, got);
                assert(irq)
                else begin
                    $fatal(1, "Pending events were lost while masked");
                end
                access(1, 20, 2, got, 4'(m));
                expect_register(20, (m & 1) != 0 ? 1 : 3);
                access(0, 44, 0, got, 4'(m));
                expect_register(20, (m & 1) != 0 ? 1 : 3);
                access(0, 0, 0, got, 4'(m));
                expect_register(20, (m & 1) != 0 ? 0 : 3);
                access(1, 20, 3, got);
                assert(!irq)
                else begin
                    $fatal(1, "IRQ did not clear");
                end
                complete_both();
                access(1, 20, 1, got, 4'(m));
                expect_register(20, (m & 1) != 0 ? 2 : 3);
                access(1, 20, 3, got);
            end
            access(1, 16, 2, got);
            complete_both();
            access(1, 8, 1, got);
            launch(1, RX, 8, 0, 32'h12b4d6e8);
            wait(rising_edges == 8);
            access(1, 20, 3, got);
            close_transfer();
            expect_register(20, 2);
            assert(irq)
            else begin
                $fatal(1, "Completion lost to simultaneous W1C");
            end
            access(0, 44, 0, got);
            assert(got == 32'h12b4d6e8 && !irq)
            else begin
                $fatal(1, "Segment acknowledge/data");
            end

            // A rejected setup write on the final falling edge preserves setup
            // while the independent completion event is still recorded.
            launch(1, TX, 8, 32'h395ac6e1, 0);
            wait(rising_edges == 8);
            access(1, 32, 0, got, 4'h1, 1);
            close_transfer();
            expect_register(32, 1);
            expect_register(20, 2);
            access(1, 16, 1, got);
            assert(!irq)
            else begin
                $fatal(1, "Segment event leaks into legacy IRQ enable");
            end
            access(1, 16, 2, got);
            assert(irq)
            else begin
                $fatal(1, "Segment IRQ enable misses pending completion");
            end
            access(1, 8, 3, got);
            arm(0, LEGACY, 8, 32'hc3, 32'h96);
            access(1, 0, 32'hc3, got);
            expect_register(20, 2);
            close_transfer();
            expect_register(20, 3);
            access(1, 20, 2, got);
            assert(!irq)
            else begin
                $fatal(1, "Legacy event leaks into segment IRQ enable");
            end
            access(1, 16, 1, got);
            assert(irq)
            else begin
                $fatal(1, "Legacy IRQ enable misses pending completion");
            end
            access(1, 20, 1, got);

            // A legacy DATA read waits through a segment and acknowledges only
            // legacy completion. A segment RX read likewise waits through DATA.
            complete_both();
            access(1, 8, 3, got);
            launch(0, RX, 32, 0, 32'hf19a35c7);
            access(0, 0, 0, got);
            assert(got == 32'h69)
            else begin
                $fatal(1, "Segment overwrote legacy DATA");
            end
            close_transfer();
            expect_register(20, 2);
            arm(0, LEGACY, 8, 32'hc3, 32'h96);
            access(1, 0, 32'hc3, got);
            access(0, 44, 0, got);
            assert(got == 32'hf19a35c7)
            else begin
                $fatal(1, "Legacy frame overwrote segment RX");
            end
            close_transfer();
            expect_register(20, 1);
            access(1, 20, 3, got);

            // STATUS.BUSY covers either engine: every poll before a quad
            // segment's final half-period reports BUSY in both status registers.
            access(1, 8, 3, got);
            for (int direction = TX; direction <= DUMMY; direction++) begin
                launch(1, direction, 8, 32'h5ac3e196, 32'h3c96a5e1);
                while (falling_edges < expected_cycles - 1) begin
                    access(0, 4, 0, got);
                    assert(got[0])
                    else begin
                        $fatal(1, "STATUS.BUSY dropped during quad segment, falling edge %0d", falling_edges);
                    end
                    access(0, 52, 0, got);
                    assert(got[0])
                    else begin
                        $fatal(1, "SEGMENT_STATUS.BUSY dropped during quad segment");
                    end
                end
                collect_segment();
                expect_register(4, 0);
            end

            // W1C of COMPLETE acknowledges RX_VALID only; DATA keeps the frame.
            access(1, 8, 2, got);
            access(1, 24, 10, got);
            foreach (w1c_masks[i]) begin
                arm(0, LEGACY, 10, 32'h1c6, 32'h2e9 ^ 32'(i));
                access(1, 0, 32'h1c6, got);
                close_transfer();
                expect_register(4, 2);
                access(1, 20, 1, got, w1c_masks[i]);
                expect_register(4, 0);
                expect_register(0, 32'h2e9 ^ 32'(i));
                expect_register(4, 0);
            end

            // HOLD set during a transfer keeps CS low through its completion;
            // the negedge monitor also checks every intervening cycle.
            for (int kind = 0; kind < 2; kind++) begin
                access(1, 12, 0, got);
                if (kind == 0) begin
                    arm(0, LEGACY, 10, 32'h0b4, 32'h35a);
                    access(1, 0, 32'h0b4, got);
                end
                else begin
                    launch(0, TX, 12, 32'h9e1, 0);
                end
                access(1, 12, 1, got);
                assert(falling_edges < expected_cycles && !cs_n)
                else begin
                    $fatal(1, "HOLD write missed the busy transfer");
                end
                close_transfer();
                #1;
                assert(!cs_n)
                else begin
                    $fatal(1, "CS rose at completion with HOLD set during the transfer");
                end
                if (kind == 0) begin
                    expect_register(0, 32'h35a);
                end
                else begin
                    expect_register(52, 2);
                    access(0, 44, 0, got);
                end
                assert(!cs_n)
                else begin
                    $fatal(1, "CS released while HOLD remains set");
                end
                access(1, 12, 0, got);
                assert(cs_n)
                else begin
                    $fatal(1, "Clearing HOLD after completion did not release CS");
                end
            end

            // CLOCKS is validated only by START. Invalid staged lengths leave
            // DATA frames, and the other register writes, free of bus errors.
            for (int quad = 0; quad < 2; quad++) begin
                for (int direction = TX; direction <= DUMMY; direction++) begin
                    for (int invalid = 0; invalid < 2; invalid++) begin
                        if (invalid == 0 || direction != DUMMY) begin
                            access(1, 32, 32'(2 * direction + quad), got);
                            access(1, 36, invalid == 0 ? 0 : (quad != 0 ? 9 : 33), got);
                            access(1, 24, 10, got);
                            access(1, 8, 2, got);
                            arm(0, LEGACY, 10, 32'h2d1, 32'h13c ^ 32'(direction));
                            access(1, 0, 32'h2d1, got);
                            access(0, 0, 0, got);
                            assert(got == (32'h13c ^ 32'(direction)))
                            else begin
                                $fatal(1, "DATA frame result with invalid staged CLOCKS");
                            end
                            close_transfer();
                            access(1, 48, 1, got, 4'hf, 1);
                        end
                    end
                end
            end
            access(1, 32, 0, got);
            access(1, 36, 8, got);

            // A DATA write presented during a segment stalls until that segment's
            // completion, then starts exactly one frame. A start while the
            // segment model is active fails as a duplicate start.
            access(1, 8, 3, got);
            access(1, 24, 8, got);
            launch(1, RX, 8, 0, 32'h7d2e94b1);
            saved_starts = starts;
            fork
                begin
                    logic [31:0] ignored;
                    access(1, 0, 32'h5a, ignored);
                end
                begin
                    close_transfer();
                    arm(0, LEGACY, 8, 32'h5a, 32'hc6);
                end
            join
            assert(starts == saved_starts + 1)
            else begin
                $fatal(1, "Held DATA write start count");
            end
            access(0, 44, 0, got);
            assert(got == 32'h7d2e94b1)
            else begin
                $fatal(1, "Held DATA write interrupted the segment");
            end
            access(0, 0, 0, got);
            assert(got == 32'hc6)
            else begin
                $fatal(1, "Held DATA frame result");
            end
            close_transfer();
            expect_register(20, 0);

            // DIVIDER merges written bytes before clamping the whole value:
            // zero in byte 0 of 0x101 selects 256; an all-zero merge selects 1.
            access(1, 8, 32'h101, got);
            access(1, 8, 0, got, 4'h1);
            expect_register(8, 32'h100);
            access(1, 8, 32'h01000001, got);
            access(1, 8, 0, got, 4'h1);
            expect_register(8, 32'h01000000);
            access(1, 8, 32'h100, got);
            access(1, 8, 0, got, 4'h2);
            expect_register(8, 1);
            access(1, 8, 32'h101, got);
            access(1, 8, 0, got, 4'h1);
            launch(0, TX, 2, 32'h2, 0);
            collect_segment();
            access(1, 24, 8, got);
            arm(0, LEGACY, 8, 32'h96, 32'h4b);
            access(1, 0, 32'h96, got);
            access(0, 0, 0, got);
            assert(got == 32'h4b)
            else begin
                $fatal(1, "DATA result at DIVIDER 256");
            end
            close_transfer();

            // CONFIG written during a segment selects the following DATA length.
            access(1, 8, 2, got);
            for (int trial = 0; trial < 2; trial++) begin
                access(1, 24, trial == 0 ? 8 : 10, got);
                launch(1, RX, 8, 0, 32'hc1e5a937);
                access(1, 24, trial == 0 ? 10 : 9, got);
                assert(falling_edges < expected_cycles)
                else begin
                    $fatal(1, "CONFIG write missed the busy segment");
                end
                expect_register(24, trial == 0 ? 10 : 9);
                collect_segment();
                arm(0, LEGACY, trial == 0 ? 10 : 9, 32'h2c5, 32'h1a3);
                access(1, 0, 32'h2c5, got);
                access(0, 0, 0, got);
                assert(got == (32'h1a3 & payload_mask(trial == 0 ? 10 : 9)))
                else begin
                    $fatal(1, "DATA result after CONFIG written during a segment");
                end
                close_transfer();
            end
            access(1, 24, 8, got);
            access(1, 20, 3, got);

            // Abort each data direction/width and dummy while SCK is high. Reset
            // also discards a held, uncompleted RX read according to mmio_if.vh.
            for (int quad = 0; quad < 2; quad++) begin
                for (int direction = TX; direction <= DUMMY; direction++) begin
                    access(1, 12, 1, got);
                    access(1, 16, 3, got);
                    launch(1'(quad), direction, 8, '1, '1);
                    wait(rising_edges == 2);
                    @(negedge clk);
                    segments.bus.valid = 1;
                    segments.bus.write = 0;
                    segments.bus.address = TEST_BASE + 40;
                    segments.bus.byte_enable = 8'hf0;
                    #1;
                    assert(!segments.bus.ready)
                    else begin
                        $fatal(1, "Busy RX read failed to stall");
                    end
                    reset_device();
                    launch(1'(quad), RX, 1, 0, 1);
                    collect_segment();
                end
            end

            // Firmware-style MMIO transactions compose command/address/dummy/data
            // phases. The flash derives both reply words from the captured address.
            for (int quad_address = 0; quad_address < 2; quad_address++) begin
                flash_enabled = 1;
                access(1, 12, 1, got);
                launch(0, TX, 8, quad_address != 0 ? 32'heb : 32'h6b, 0);
                collect_segment();
                launch(1'(quad_address), TX, quad_address != 0 ? 6 : 24, 32'h123456, 0);
                collect_segment();
                launch(1, DUMMY, quad_address != 0 ? 6 : 8, 0, 0);
                collect_segment();
                launch(1, RX, 8, 0, flash_word(24'h123456));
                collect_segment();
                launch(1, RX, 8, 0, flash_word(24'h12345a));
                collect_segment();
                access(1, 12, 0, got);
                flash_enabled = 0;
            end
            assert(flash_transactions == 2)
            else begin
                $fatal(1, "Flash transaction count");
            end

            done = 1'b1;
        end

        initial begin
            repeat (2000000) begin
                @(posedge clk);
            end
            if (!done) begin
                $fatal(1, "QSPI timeout");
            end
        end
