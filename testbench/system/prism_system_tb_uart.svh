// Two boot services receive separate images through their UART pins. Check both
// application replies and each SoC's private RAM.
// Run: make sim verification/configs/system_uart.toml BENCH=prism_system_tb CASE=uart

        byte unsigned image0[IMAGE_BYTES];
        byte unsigned image1[IMAGE_BYTES];
        byte unsigned received0[$];
        byte unsigned received1[$];
        for (genvar channel = 0; channel < 2; channel++) begin : receivers
            initial forever begin
                byte unsigned value;
                @(negedge tx[channel]);
                if (n_rst) begin
                    repeat (UART_DIVIDER + UART_DIVIDER / 2) begin
                        @(negedge clk);
                    end
                    for (int i = 0; i < 8; i++) begin
                        value[i] = tx[channel];
                        repeat (UART_DIVIDER) begin
                            @(negedge clk);
                        end
                    end
                    if (!tx[channel]) begin
                        $fatal(1, "UART channel %0d stop bit", channel);
                    end
                    if (channel == 0) begin
                        received0.push_back(value);
                    end
                    else begin
                        received1.push_back(value);
                    end
                end
            end
        end

        task automatic send_byte(input int channel, input byte unsigned value);
            @(negedge clk);
            rx[channel] = 0;
            repeat (UART_DIVIDER) begin
                @(negedge clk);
            end
            for (int i = 0; i < 8; i++) begin
                rx[channel] = value[i];
                repeat (UART_DIVIDER) begin
                    @(negedge clk);
                end
            end
            rx[channel] = 1;
            repeat (UART_DIVIDER) begin
                @(negedge clk);
            end
        endtask

        task automatic expect_byte(input int channel, input byte unsigned expected);
            int ticks;
            byte unsigned got;
            ticks = 0;
            while ((channel == 0 ? received0.size() == 0 : received1.size() == 0) && ticks < 2000000) begin
                @(negedge clk);
                ticks++;
            end
            if (channel == 0) begin
                if (received0.size() == 0) begin
                    $fatal(1, "UART channel 0 response timeout %x", expected);
                end
                got = received0.pop_front();
            end
            else begin
                if (received1.size() == 0) begin
                    $fatal(1, "UART channel 1 response timeout %x", expected);
                end
                got = received1.pop_front();
            end
            if (got != expected) begin
                $fatal(1, "UART channel %0d got %x expected %x", channel, got, expected);
            end
        endtask

        task automatic send_word(input int channel, input logic [31:0] value);
            for (int i = 0; i < 4; i++) begin
                send_byte(channel, value[8*i+:8]);
            end
        endtask

        task automatic load(input int channel, input int size, input logic [31:0] crc);
            send_byte(channel, "P");
            send_byte(channel, "R");
            send_byte(channel, "S");
            send_byte(channel, "M");
            expect_byte(channel, "P");
            expect_byte(channel, "B");
            expect_byte(channel, "L");
            expect_byte(channel, "3");
            send_word(channel, size);
            send_word(channel, crc);
            expect_byte(channel, "H");
            for (int i = 0; i < size; i++) begin
                send_byte(channel, channel == 0 ? image0[i] : image1[i]);
            end
            expect_byte(channel, "K");
            expect_byte(channel, channel == 0 ? "A" : "B");
        endtask

        initial begin
            string path0;
            string path1;
            int size0;
            int size1;
            logic [31:0] crc0;
            logic [31:0] crc1;
            logic [31:0] initial_other;
            logic [31:0] first_word;
            if (!$value$plusargs("IMAGE0=%s", path0) || !$value$plusargs("IMAGE1=%s", path1) ||
                !$value$plusargs("SIZE0=%d", size0) || !$value$plusargs("SIZE1=%d", size1) ||
                !$value$plusargs("CRC0=%h", crc0) || !$value$plusargs("CRC1=%h", crc1)) begin
                $fatal(1, "UART image arguments");
            end
            $readmemh(path0, image0);
            $readmemh(path1, image1);
            repeat (8) begin
                @(negedge clk);
            end
            n_rst = 1;
            repeat (5000) begin
                @(negedge clk);
            end
            initial_other = debug1;
            load(0, size0, crc0);
            if (debug1 !== initial_other || received1.size() != 0) begin
                $fatal(1, "First upload disturbs second SoC");
            end
            first_word = debug0;
            load(1, size1, crc1);
            if (debug0 !== first_word || received0.size() != 0) begin
                $fatal(1, "Second upload disturbs first SoC");
            end
            $display("PASS prism_system_tb CASE=uart");
            $finish;
        end

        initial begin
            #1000000000; // 1 s of simulated time
            $fatal(1, "System UART timeout");
        end
