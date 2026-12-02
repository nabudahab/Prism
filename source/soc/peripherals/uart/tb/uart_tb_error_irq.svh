// A pin model sends frames with DIVIDER=8 and a low stop bit, and a decoder logs TX
// frames. Check byte retention, DMA requests, masked events, interrupt clearing and
// reset. During a TX frame, with RX, error and IRQ state set, every class of invalid
// beat must complete in its first cycle with error and leave registers, the RX byte,
// irq and the TX stream unchanged. An RX read without byte 0 on the delivering edge
// leaves an overrun; an RX read during the stop bit frees the holding register for
// the arriving byte; a STATUS write with bit 1 leaves TX_COMPLETE pending. A low stop
// bit delivers its byte and FRAME_ERROR stays set through a following good frame; a
// low pulse shorter than half a bit delivers no byte and sets no error.
// Run: make sim source/soc/peripherals/uart/component.toml BENCH=uart_tb

        logic clk = 0;
        logic n_rst = 0;
        logic rx = 1;
        logic tx;
        logic tx_request;
        logic rx_request;
        logic irq;
        bit case_done = 0;
        mmio_if bus();
        always #5 begin
            clk = !clk;
        end
        assign done[1] = case_done;
        assign error_irq.bus.clk = clk;
        assign error_irq.bus.n_rst = n_rst;
        uart DUT(.bus(bus), .rx(rx), .tx(tx), .irq(irq),
            .tx_request(tx_request), .rx_request(rx_request));

        int tx_edges = 0;
        bit expected_rx = 0;
        always @(posedge clk) begin : request_monitor
            bit receiving;
            bit reading;
            if (!n_rst) begin
                tx_edges = 0;
                expected_rx = 0;
            end
            else begin
                receiving = error_irq.DUT.rx_state == error_irq.DUT.RX_STOP && error_irq.DUT.rx_count == 0;
                reading = error_irq.bus.valid && error_irq.bus.ready && !error_irq.bus.error &&
                    !error_irq.bus.write && error_irq.bus.address[4:3] == 0 && error_irq.bus.byte_enable[4];
                if (receiving) begin
                    expected_rx = 1;
                end
                else if (reading) begin
                    expected_rx = 0;
                end
                if (error_irq.bus.valid && error_irq.bus.ready && !error_irq.bus.error &&
                    error_irq.bus.write && error_irq.bus.address[4:3] == 0 && error_irq.bus.byte_enable[0]) begin
                    // A TX write completes only after the previous frame's stop bit.
                    if (tx_edges != 0) begin
                        $fatal(1, "UART error_irq TX write completed %0d edges before the previous frame ended", tx_edges);
                    end
                    tx_edges = 80; // Ten frame bits at DIVIDER=8.
                end
                else if (tx_edges > 0) begin
                    tx_edges--;
                end
            end
            #1;
            if (tx_request !== (tx_edges == 0) || rx_request !== expected_rx) begin
                $fatal(1, "UART error_irq request edge t=%0t tx=%b edges=%0d rx=%b expected=%b",
                    $time, tx_request, tx_edges, rx_request, expected_rx);
            end
        end

        // Decode each TX frame at bit centers: four clocks into the start bit, then
        // every DIVIDER=8 clocks.
        int tx_frames = 0;
        logic [7:0] tx_last = 0;
        always begin : tx_decoder
            logic [7:0] value;
            @(negedge tx);
            repeat (4) begin
                @(posedge clk);
            end
            for (int bit_index = 0; bit_index < 8; bit_index++) begin
                repeat (8) begin
                    @(posedge clk);
                end
                value[bit_index] = tx;
            end
            repeat (8) begin
                @(posedge clk);
            end
            if (!tx) begin
                $fatal(1, "UART error_irq TX stop bit low");
            end
            tx_last = value;
            tx_frames++;
        end

        // Present one beat that the register contract rejects. It must complete
        // on its first edge with error, so it never waits behind a TX frame.
        task automatic invalid_beat(input bit writing,
            input logic [31:0] address,
            input logic [7:0] byte_enable);
            @(negedge clk);
            error_irq.bus.valid = 1;
            error_irq.bus.write = writing;
            error_irq.bus.address = address;
            error_irq.bus.byte_enable = byte_enable;
            error_irq.bus.write_data = '1;
            #1;
            if (!error_irq.bus.ready || !error_irq.bus.error) begin
                $fatal(1, "UART invalid beat write=%0d address=%h byte_enable=%h ready=%b error=%b",
                    writing, address, byte_enable, error_irq.bus.ready, error_irq.bus.error);
            end
            @(posedge clk);
            @(negedge clk);
            error_irq.bus.valid = 0;
        endtask

        task automatic access(input bit writing,
            input int offset,
            input logic [31:0] value,
            output logic [31:0] got);
            @(negedge clk);
            error_irq.bus.valid = 1;
            error_irq.bus.write = writing;
            error_irq.bus.address = 32'(offset) & 32'hfffffff8;
            error_irq.bus.byte_enable = offset[2] ? 8'hf0 : 8'h0f;
            error_irq.bus.write_data = offset[2] ? {value, 32'b0} : {32'b0, value};
            do begin
                @(posedge clk);
            end while (!error_irq.bus.ready);
            assert (!error_irq.bus.error)
                else begin
                    $fatal(1, "FAIL: UART IRQ MMIO at %0d", offset);
                end
            got = offset[2] ? error_irq.bus.read_data[63:32] : error_irq.bus.read_data[31:0];
            @(negedge clk);
            error_irq.bus.valid = 0;
        endtask

        // DIVIDER=8 gives eight receiving clocks per start, data or stop bit.
        task automatic receive_byte(input logic [7:0] value, input bit stop_bit);
            @(negedge clk);
            rx = 0;
            repeat (8) begin
                @(negedge clk);
            end
            for (int bit_index = 0; bit_index < 8; bit_index++) begin
                rx = value[bit_index];
                repeat (8) begin
                    @(negedge clk);
                end
            end
            rx = stop_bit;
            repeat (8) begin
                @(negedge clk);
            end
            rx = 1;
            repeat (4) begin
                @(negedge clk);
            end
        endtask

        initial begin
            logic [31:0] got;
            error_irq.bus.valid = 0;
            error_irq.bus.write = 0;
            error_irq.bus.address = 0;
            error_irq.bus.write_data = 0;
            error_irq.bus.byte_enable = 0;
            repeat (3) begin
                @(negedge clk);
            end
            n_rst = 1;
            access(1, DIVIDER, 8, got);
            access(1, TX, 'h55, got);
            repeat (120) begin
                @(negedge clk);
            end
            access(0, IRQ_PENDING, 0, got);
            assert (got == TX_COMPLETE && !irq)
                else begin
                    $fatal(1, "FAIL: masked TX completion retention");
                end
            access(1, IRQ_ENABLE, TX_COMPLETE, got);
            assert (irq)
                else begin
                    $fatal(1, "FAIL: TX completion IRQ");
                end
            access(1, IRQ_PENDING, TX_COMPLETE, got);
            assert (!irq)
                else begin
                    $fatal(1, "FAIL: TX completion W1C");
                end
            access(1, IRQ_ENABLE, 0, got);
            // The second byte arrives unread behind the first and has a low stop bit.
            receive_byte('h96, 1);
            fork
                begin
                    receive_byte('hab, 0);
                end
                begin
                    // Complete the W1C on the edge that samples the stop bit.
                    wait (error_irq.DUT.rx_state == error_irq.DUT.RX_STOP && error_irq.DUT.rx_count == 0);
                    access(1, STATUS, OVERRUN | FRAME_ERROR, got);
                end
            join
            access(0, STATUS, 0, got);
            if ((got & (OVERRUN | FRAME_ERROR)) !== (OVERRUN | FRAME_ERROR)) begin
                $fatal(1, "UART coincident STATUS W1C must preserve OVERRUN and FRAME_ERROR, STATUS=%h", got);
            end
            access(0, IRQ_PENDING, 0, got);
            assert (got == (RX_VALID | OVERRUN | FRAME_ERROR) && !irq)
                else begin
                    $fatal(1, "FAIL: masked RX/error retention");
                end
            // All-ones data would send 0xff, clear every W1C flag, set every
            // IRQ_ENABLE bit and change DIVIDER if any invalid beat took effect.
            // A read that took effect would consume the RX byte.
            access(1, IRQ_ENABLE, OVERRUN, got);
            access(1, TX, 'h3c, got);
            begin
                int frames_before;
                frames_before = tx_frames;
                // No enabled byte.
                invalid_beat(1, 32'h00, 8'h00);
                invalid_beat(0, 32'h00, 8'h00);
                // Both words of the beat: TX+RX, STATUS+DIVIDER, IRQ_ENABLE+IRQ_PENDING.
                invalid_beat(1, 32'h00, 8'h11);
                invalid_beat(0, 32'h00, 8'h11);
                invalid_beat(1, 32'h08, 8'hff);
                invalid_beat(1, 32'h10, 8'h11);
                // Offsets 0x18 and 0x1c lie outside the six registers.
                invalid_beat(1, 32'h18, 8'h0f);
                invalid_beat(1, 32'h18, 8'hf0);
                invalid_beat(0, 32'h18, 8'hf0);
                access(0, STATUS, 0, got);
                if (got != (FRAME_ERROR | OVERRUN | (1 << STATUS_RX_VALID))) begin
                    $fatal(1, "UART invalid beats changed STATUS=%h or finished the frame early", got);
                end
                access(0, DIVIDER, 0, got);
                if (got != 8) begin
                    $fatal(1, "UART invalid beats changed DIVIDER=%h", got);
                end
                access(0, IRQ_ENABLE, 0, got);
                if (got != OVERRUN || !irq) begin
                    $fatal(1, "UART invalid beats changed IRQ_ENABLE=%h irq=%b", got, irq);
                end
                wait (tx_frames == frames_before + 1);
                repeat (120) begin
                    @(negedge clk);
                end
                if (tx_frames != frames_before + 1 || tx_last != 'h3c) begin
                    $fatal(1, "UART invalid beats changed the TX stream frames=%0d last=%h",
                        tx_frames - frames_before, tx_last);
                end
                access(0, IRQ_PENDING, 0, got);
                if (got != (RX_VALID | TX_COMPLETE | OVERRUN | FRAME_ERROR)) begin
                    $fatal(1, "UART invalid beats changed IRQ_PENDING=%h", got);
                end
                access(1, IRQ_PENDING, TX_COMPLETE, got);
            end
            access(1, IRQ_ENABLE, OVERRUN | FRAME_ERROR, got);
            assert (irq)
                else begin
                    $fatal(1, "FAIL: UART error IRQ");
                end
            access(1, IRQ_PENDING, OVERRUN | FRAME_ERROR, got);
            access(0, IRQ_PENDING, 0, got);
            assert (got == RX_VALID && !irq)
                else begin
                    $fatal(1, "FAIL: error W1C preserves RX");
                end
            access(0, RX, 0, got);
            assert (got == 'h96)
                else begin
                    $fatal(1, "FAIL: overrun replaced holding byte");
                end
            // A read completes on the edge that installs the second frame.
            receive_byte('h61, 1);
            fork
                begin
                    receive_byte('h7e, 1);
                end
                begin
                    do begin
                        @(negedge clk);
                    end while (!(error_irq.DUT.rx_state == error_irq.DUT.RX_STOP && error_irq.DUT.rx_count == 0));
                    error_irq.bus.valid = 1;
                    error_irq.bus.write = 0;
                    error_irq.bus.address = 0;
                    error_irq.bus.byte_enable = 8'h10;
                    @(posedge clk);
                    if (!error_irq.bus.ready || error_irq.bus.read_data[39:32] != 8'h61 || !rx_request) begin
                        $fatal(1, "UART coincident RX read must consume holding byte");
                    end
                    #1;
                    if (!rx_request) begin
                        $fatal(1, "UART coincident arrival must keep RX request asserted");
                    end
                    @(negedge clk);
                    error_irq.bus.valid = 0;
                end
            join
            access(0, RX, 0, got);
            if (got != 'h7e || rx_request) begin
                $fatal(1, "UART replacement RX byte/read request");
            end

            // An RX read without byte 0 has no register effect, even on the
            // edge that delivers a byte behind an unread one: that byte is
            // dropped and OVERRUN raises the enabled irq after the edge.
            access(1, IRQ_ENABLE, OVERRUN, got);
            receive_byte('h3a, 1);
            fork
                begin
                    receive_byte('hc5, 1);
                end
                begin
                    do begin
                        @(negedge clk);
                    end while (!(error_irq.DUT.rx_state == error_irq.DUT.RX_STOP && error_irq.DUT.rx_count == 0));
                    error_irq.bus.valid = 1;
                    error_irq.bus.write = 0;
                    error_irq.bus.address = 0;
                    error_irq.bus.byte_enable = 8'h20;
                    #1;
                    if (irq) begin
                        $fatal(1, "UART overrun irq before the delivering edge");
                    end
                    @(posedge clk);
                    if (!error_irq.bus.ready || error_irq.bus.error || error_irq.bus.read_data[39:32] != 8'h3a) begin
                        $fatal(1, "UART RX read without byte 0 must complete and return the holding byte");
                    end
                    #1;
                    if (!irq || !rx_request) begin
                        $fatal(1, "UART RX read without byte 0 consumed the holding byte instead of recording overrun");
                    end
                    @(negedge clk);
                    error_irq.bus.valid = 0;
                end
            join
            access(0, STATUS, 0, got);
            if (got != (STATUS_OVERRUN | (1 << STATUS_RX_VALID) | 1)) begin
                $fatal(1, "UART RX read without byte 0 must leave OVERRUN and RX_VALID, STATUS=%h", got);
            end
            access(0, RX, 0, got);
            if (got != 'h3a) begin
                $fatal(1, "UART RX read without byte 0 replaced the holding byte with %h", got);
            end
            access(1, STATUS, STATUS_OVERRUN, got);
            if (irq) begin
                $fatal(1, "UART OVERRUN W1C did not drop irq");
            end

            // A full RX read completing mid stop bit consumes the holding byte,
            // so the arriving byte replaces it without an overrun.
            receive_byte('h5c, 1);
            fork
                begin
                    receive_byte('ha3, 1);
                end
                begin
                    logic [31:0] read_byte;
                    wait (error_irq.DUT.rx_state == error_irq.DUT.RX_STOP && error_irq.DUT.rx_count == 5);
                    access(0, RX, 0, read_byte);
                    if (read_byte != 'h5c || !(error_irq.DUT.rx_state == error_irq.DUT.RX_STOP && error_irq.DUT.rx_count != 0)) begin
                        $fatal(1, "UART stop-bit RX read returned %h or missed the stop bit", read_byte);
                    end
                    if (rx_request) begin
                        $fatal(1, "UART RX read during the stop bit did not consume the holding byte");
                    end
                end
            join
            if (irq) begin
                $fatal(1, "UART RX read during the stop bit left an overrun irq");
            end
            access(0, STATUS, 0, got);
            if (got != ((1 << STATUS_RX_VALID) | 1)) begin
                $fatal(1, "UART RX read during the stop bit must leave only RX_VALID, STATUS=%h", got);
            end

            // STATUS bit 1 is read-only RX_VALID. Writing it acknowledges neither
            // the held byte nor the separate TX_COMPLETE event.
            access(1, TX, 'h81, got);
            wait (tx_edges == 0);
            access(1, IRQ_ENABLE, TX_COMPLETE, got);
            if (!irq) begin
                $fatal(1, "UART TX completion irq");
            end
            access(1, STATUS, 32'h2, got);
            if (!irq) begin
                $fatal(1, "UART STATUS bit 1 write dropped the TX_COMPLETE irq");
            end
            access(0, IRQ_PENDING, 0, got);
            if (got != (RX_VALID | TX_COMPLETE)) begin
                $fatal(1, "UART STATUS bit 1 write changed IRQ_PENDING=%h", got);
            end
            access(1, IRQ_PENDING, TX_COMPLETE, got);
            if (irq) begin
                $fatal(1, "UART TX_COMPLETE W1C did not drop irq");
            end
            access(0, RX, 0, got);
            if (got != 'ha3 || rx_request) begin
                $fatal(1, "UART byte after stop-bit read=%h request=%b", got, rx_request);
            end

            // A low stop bit delivers its byte and sets FRAME_ERROR, which stays
            // set through the next good frame until a W1C clears it. The idle
            // gap lets the low stop bit's tail pass as a rejected start.
            receive_byte('h4b, 0);
            repeat (16) begin
                @(negedge clk);
            end
            access(0, STATUS, 0, got);
            if (got != (FRAME_ERROR | (1 << STATUS_RX_VALID) | 1)) begin
                $fatal(1, "UART low stop bit STATUS=%h", got);
            end
            access(0, RX, 0, got);
            if (got != 'h4b) begin
                $fatal(1, "UART low stop bit delivered %h", got);
            end
            receive_byte('hd2, 1);
            access(0, STATUS, 0, got);
            if (got != (FRAME_ERROR | (1 << STATUS_RX_VALID) | 1)) begin
                $fatal(1, "UART good frame after a framing error left STATUS=%h", got);
            end
            access(0, RX, 0, got);
            if (got != 'hd2) begin
                $fatal(1, "UART good frame after a framing error delivered %h", got);
            end
            access(1, STATUS, FRAME_ERROR, got);
            access(0, STATUS, 0, got);
            if (got != 1) begin
                $fatal(1, "UART FRAME_ERROR W1C left STATUS=%h", got);
            end

            // Three low clocks end before the start bit's center four clocks
            // in. Wait longer than a frame: no byte or error appears, and the
            // receiver takes the next frame from its own start bit.
            @(negedge clk);
            rx = 0;
            repeat (3) begin
                @(negedge clk);
            end
            rx = 1;
            repeat (100) begin
                @(negedge clk);
            end
            access(0, IRQ_PENDING, 0, got);
            if (got != 0) begin
                $fatal(1, "UART short start pulse set IRQ_PENDING=%h", got);
            end
            receive_byte('h69, 1);
            access(0, RX, 0, got);
            if (got != 'h69) begin
                $fatal(1, "UART frame after a short start pulse delivered %h", got);
            end
            access(0, STATUS, 0, got);
            if (got != 1) begin
                $fatal(1, "UART frame after a short start pulse left STATUS=%h", got);
            end
            n_rst = 0;
            #1;
            if (!tx_request || rx_request) begin
                $fatal(1, "UART asynchronous reset request levels");
            end
            assert (!irq)
                else begin
                    $fatal(1, "FAIL: reset IRQ suppression");
                end
            case_done = 1;
        end

        initial begin
            #100000;
            if (!case_done) begin
                $fatal(1, "FAIL: UART error IRQ timeout");
            end
        end
