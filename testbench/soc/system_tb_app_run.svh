// Application case: decode UART 8N1, match EXPECT and optional GPIO output,
// send one triggered RX byte, or finish on terminal masked WFI after cleanup.
// TIMEOUT_MS bounds simulated time; independent clocks follow loader timing.
// The ROM starts the preloaded image as a retained restart, which leaves the
// UART as reset. The bench writes DIVIDER first, so the application finds the
// BAUD rate that the boot service sets before an upload.
// Run: make sim configs/base.toml BENCH=system_tb CASE=application_interrupts
        string transcript = "";
        string expected = "";
        bit has_expect;
        bit expect_matched = 0;
        bit decoding_uart = 0;
        bit rx_triggered = 0;
        int timeout_ms;
        initial begin
            restart_application = 1;
            debug_bus.valid = 1'b0;
            debug_bus.operation = memory_bus_pkg::MEMORY_READ;
            debug_bus.address = '0;
            debug_bus.write_data = '0;
            debug_bus.byte_enable = '0;
            has_expect = $value$plusargs("EXPECT=%s", expected);
            if (!$value$plusargs("TIMEOUT_MS=%d", timeout_ms)) begin
                $fatal(1, "TIMEOUT_MS is required");
            end
            repeat (4) begin
                @(negedge clk);
            end

            n_rst = 1;
            // The hart leaves reset on this edge. The bus serves this write in
            // order, before any application access.
            wait (system_tb.app.dut.cpu_n_rst);
            @(negedge clk);
            debug_bus.operation = memory_bus_pkg::MEMORY_WRITE;
            debug_bus.address = BOOT_UART_BASE + 32'd8;
            debug_bus.write_data = {32'(BIT_CLOCKS), 32'b0}; // DIVIDER is the upper word, offset 0x0c.
            debug_bus.byte_enable = 8'hf0;
            debug_bus.valid = 1'b1;
            do begin
                @(posedge clk);
            end while (!debug_bus.complete);
            assert (!debug_bus.error)
                else begin
                    $fatal(1, "UART DIVIDER write at %h", BOOT_UART_BASE + 32'd12);
                end
            @(negedge clk);
            debug_bus.valid = 1'b0;
        end

        initial forever begin
            byte unsigned value;
            @(negedge uart_tx);
            if (n_rst) begin
                decoding_uart = 1;
                // Half a bit to the middle of the start bit, then one bit per sample.
                repeat (BIT_CLOCKS / 2) begin
                    @(negedge peripheral_clk);
                end

                assert (!uart_tx)
                    else begin
                        $fatal(1, "UART start bit: %s", transcript);
                    end
                for (int b = 0; b < 8; b++) begin
                    repeat (BIT_CLOCKS) begin
                        @(negedge peripheral_clk);
                    end

                    value[b] = uart_tx;
                end
                repeat (BIT_CLOCKS) begin
                    @(negedge peripheral_clk);
                end

                assert (uart_tx)
                    else begin
                        $fatal(1, "UART stop bit: %s", transcript);
                    end
                transcript = {transcript, value};
                $write("%c", value);
                $fflush();
                if (RX_TRIGGER != "" && transcript.len() >= RX_TRIGGER.len() &&
                    transcript.substr(transcript.len() - RX_TRIGGER.len(), transcript.len() - 1) == RX_TRIGGER) begin
                    rx_triggered = 1;
                end
                if (has_expect && transcript.len() >= expected.len() &&
                    transcript.substr(transcript.len() - expected.len(), transcript.len() - 1) == expected) begin
                    expect_matched = 1;
                end
                decoding_uart = 0;
            end
        end

        initial begin
            wait (expect_matched && application_outputs_match && !decoding_uart);
            if (PERFORMANCE_PROFILE) begin
                #1ps; // Include the hart edge if it coincides with UART completion.
                finish_performance(1'b1);
            end
            $display("\nPASS: application UART EXPECT matched");
            $finish;
        end

        initial begin
            wait (n_rst && !has_expect && halted);
            wait (application_outputs_match);
            finish_performance(1'b0);
            $display("\nPASS: application masked-WFI completion");
            $finish;
        end

        initial begin
            // Let the argument-reading initial block run before scheduling timeout.
            #1;
            #(64'(timeout_ms) * 1000000);
            $fatal(1, "Application timeout after %0d simulated ms; UART transcript:\n%s", timeout_ms, transcript);
        end

        initial begin
            if (RX_TRIGGER != "") begin
                wait (rx_triggered);
                // Fifteen bit periods leave the prompting UART frame and RX setup time.
                repeat (15 * BIT_CLOCKS) begin
                    @(negedge peripheral_clk);
                end
                uart_rx = 0;
                repeat (BIT_CLOCKS) begin
                    @(negedge peripheral_clk);
                end
                for (int bit_index = 0; bit_index < 8; bit_index++) begin
                    uart_rx = RX_BYTE[bit_index];
                    repeat (BIT_CLOCKS) begin
                        @(negedge peripheral_clk);
                    end
                end
                uart_rx = 1;
                repeat (BIT_CLOCKS) begin
                    @(negedge peripheral_clk);
                end
            end
        end
