// Loop TX to RX. Check the DIVIDER minimum, partial DIVIDER writes, reception, consuming
// reads, blocking TX, overrun clearing and DMA requests. A stalled TX byte must arrive
// unchanged, and fields left without valid after it completes must write no register.
// Run: make sim source/soc/peripherals/uart/component.toml BENCH=uart_tb

        logic clk = 0;
        logic n_rst = 0;
        always #5 begin
            clk = !clk;
        end
        mmio_if bus();
        logic tx;
        logic tx_request;
        logic rx_request;
        bit case_done = 0;
        assign done[0] = case_done;
        assign loopback.bus.clk = clk;
        assign loopback.bus.n_rst = n_rst;
        uart DUT(.bus(bus), .rx(tx), .tx(tx), .irq(),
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
                receiving = loopback.DUT.rx_state == loopback.DUT.RX_STOP && loopback.DUT.rx_count == 0;
                reading = loopback.bus.valid && loopback.bus.ready && !loopback.bus.error &&
                    !loopback.bus.write && loopback.bus.address[4:3] == 0 && loopback.bus.byte_enable[4];
                if (receiving) begin
                    expected_rx = 1;
                end
                else if (reading) begin
                    expected_rx = 0;
                end
                if (loopback.bus.valid && loopback.bus.ready && !loopback.bus.error &&
                    loopback.bus.write && loopback.bus.address[4:3] == 0 && loopback.bus.byte_enable[0]) begin
                    // A TX write completes only after the previous frame's stop bit.
                    if (tx_edges != 0) begin
                        $fatal(1, "UART loopback TX write completed %0d edges before the previous frame ended", tx_edges);
                    end
                    tx_edges = 80; // Ten frame bits at DIVIDER=8.
                end
                else if (tx_edges > 0) begin
                    tx_edges--;
                end
            end
            #1;
            if (tx_request !== (tx_edges == 0) || rx_request !== expected_rx) begin
                $fatal(1, "UART loopback request edge t=%0t tx=%b edges=%0d rx=%b expected=%b",
                    $time, tx_request, tx_edges, rx_request, expected_rx);
            end
        end

        task automatic access(input bit writing,
            input logic [31:0] address,
            input logic [31:0] value,
            output logic [31:0] got,
            input bit expected_error = 0,
            input logic [3:0] lanes = 4'hf);
            @(negedge clk);
            loopback.bus.valid = 1;
            loopback.bus.write = writing;
            loopback.bus.address = {address[31:3], 3'b0};
            loopback.bus.write_data = address[2] ? {value, 32'b0} : {32'b0, value};
            loopback.bus.byte_enable = address[2] ? {lanes, 4'b0} : {4'b0, lanes};
            do begin
                @(posedge clk);
            end while (!loopback.bus.ready);
            assert (loopback.bus.error == expected_error)
                else begin
                    $fatal(1, "FAIL: UART bus %x", address);
                end
            got = address[2] ? loopback.bus.read_data[63:32] : loopback.bus.read_data[31:0];
            @(negedge clk);
            loopback.bus.valid = 0;
        endtask

        initial begin
            logic [31:0] got;
            int short_divider[3] = '{0, 1, 7};
            loopback.bus.valid = 0;
            loopback.bus.write = 0;
            loopback.bus.address = 0;
            loopback.bus.write_data = 0;
            loopback.bus.byte_enable = 0;
            repeat (3) begin
                @(negedge clk);
            end
            n_rst = 1;
            // DIVIDER stores any written value below 8 as 8.
            foreach (short_divider[i]) begin
                access(1, memory_map_pkg::UART_BASE + DIVIDER, short_divider[i], got);
                access(0, memory_map_pkg::UART_BASE + DIVIDER, 0, got);
                assert (got == 8)
                    else begin
                        $fatal(1, "FAIL: DIVIDER write %0d read %0d", short_divider[i], got);
                    end
            end
            // A DIVIDER write replaces only its enabled bytes, and the minimum
            // of 8 applies to the merged value, not to the written bytes.
            begin
                logic [31:0] expected;
                logic [31:0] written;
                expected = 32'h1234_5678;
                written = 32'hf3e2_d1c0;
                access(1, memory_map_pkg::UART_BASE + DIVIDER, expected, got);
                for (int lane = 0; lane < 4; lane++) begin
                    expected[8*lane +: 8] = written[8*lane +: 8];
                    access(1, memory_map_pkg::UART_BASE + DIVIDER, written, got, 0, 4'(1 << lane));
                    access(0, memory_map_pkg::UART_BASE + DIVIDER, 0, got);
                    assert (got == expected)
                        else begin
                            $fatal(1, "FAIL: DIVIDER byte %0d write read %h expected %h", lane, got, expected);
                        end
                end
                access(1, memory_map_pkg::UART_BASE + DIVIDER, 32'h0000_0200, got);
                access(1, memory_map_pkg::UART_BASE + DIVIDER, 32'h0000_0003, got, 0, 4'b0001);
                access(0, memory_map_pkg::UART_BASE + DIVIDER, 0, got);
                assert (got == 32'h0000_0203)
                    else begin
                        $fatal(1, "FAIL: DIVIDER byte 0 write 3 above 0x200 read %h", got);
                    end
                access(1, memory_map_pkg::UART_BASE + DIVIDER, 32'h0000_0000, got, 0, 4'b0010);
                access(0, memory_map_pkg::UART_BASE + DIVIDER, 0, got);
                assert (got == 8)
                    else begin
                        $fatal(1, "FAIL: DIVIDER byte 1 write leaving 3 read %h", got);
                    end
            end
            // Eight clocks per bit keep loopback frames short.
            access(1, memory_map_pkg::UART_BASE + DIVIDER, 8, got);
            access(1, memory_map_pkg::UART_BASE + TX, 'ha5, got);
            do begin
                access(0, memory_map_pkg::UART_BASE + STATUS, 0, got);
            end while (!got[STATUS_RX_VALID]);
            access(0, memory_map_pkg::UART_BASE + RX, 0, got);
            assert (got == 'ha5)
                else begin
                    $fatal(1, "FAIL: UART byte %x", got);
                end
            access(0, memory_map_pkg::UART_BASE + STATUS, 0, got);
            assert (!got[STATUS_RX_VALID])
                else begin
                    $fatal(1, "FAIL: RX read side effect");
                end
            // The second TX request waits for the first frame. Both received
            // bytes remain unread, so the second arrival sets OVERRUN.
            access(1, memory_map_pkg::UART_BASE + TX, 'h12, got);
            access(1, memory_map_pkg::UART_BASE + TX, 'h34, got);
            wait (loopback.DUT.overrun);
            access(1, memory_map_pkg::UART_BASE + STATUS, STATUS_OVERRUN, got);
            assert (!loopback.DUT.overrun)
                else begin
                    $fatal(1, "FAIL: STATUS W1C overrun");
                end
            access(0, memory_map_pkg::UART_BASE + RX, 0, got);
            assert (got == 'h12)
                else begin
                    $fatal(1, "FAIL: byte kept through overrun %x", got);
                end
            // The second write stalls behind the first frame. From the next clock
            // edge, the fields name a DIVIDER write without valid.
            access(1, memory_map_pkg::UART_BASE + TX, 'h56, got);
            access(1, memory_map_pkg::UART_BASE + TX, 'ha9, got);
            loopback.bus.address = (memory_map_pkg::UART_BASE + DIVIDER) & 32'hfffffff8;
            loopback.bus.byte_enable = 8'hf0;
            loopback.bus.write_data = {32'd16, 32'b0};
            repeat (2) begin
                @(negedge clk);
            end
            access(0, memory_map_pkg::UART_BASE + DIVIDER, 0, got);
            assert (got == 8)
                else begin
                    $fatal(1, "FAIL: idle fields wrote DIVIDER %0d after a stalled write", got);
                end
            access(0, memory_map_pkg::UART_BASE + RX, 0, got);
            assert (got == 'h56)
                else begin
                    $fatal(1, "FAIL: byte before the stalled write %x", got);
                end
            do begin
                access(0, memory_map_pkg::UART_BASE + STATUS, 0, got);
            end while (!got[STATUS_RX_VALID]);
            access(0, memory_map_pkg::UART_BASE + RX, 0, got);
            assert (got == 'ha9)
                else begin
                    $fatal(1, "FAIL: stalled TX byte %x", got);
                end
            case_done = 1;
        end

        initial begin
            repeat (10000) begin
                @(posedge clk);
            end
            if (!case_done) begin
                $fatal(1, "FAIL: UART loopback timeout");
            end
        end
