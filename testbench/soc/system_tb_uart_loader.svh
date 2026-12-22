// uart_loader case: serial host checks loader framing, validation, CRC, timeout and replacement.
// Run: make sim configs/base.toml BENCH=system_tb CASE=uart_loader_25
        byte unsigned image_a[int unsigned];
        byte unsigned image_b[int unsigned];
        byte unsigned received[$];
        string file_a;
        string file_b;
        int len_a;
        int len_b;
        logic [31:0] crc_a;
        logic [31:0] crc_b;
        localparam int APP_HEADER_WORDS = 9; // prism_ram_app_v4, boot/image.h
        // Host receiver: each start edge outside reset is sampled at bit centres
        // (1.5 bit periods to data bit 0) and appended to received.
        initial forever begin : decode_tx
            byte unsigned value;
            @(negedge uart_tx);
            if (n_rst) begin
                repeat (BIT_DIV+BIT_DIV/2) begin
                    @(negedge clk);
                end

                for (int bit_index=0;bit_index<8;bit_index++) begin
                    value[bit_index]=uart_tx;
                    repeat (BIT_DIV) begin
                        @(negedge clk);
                    end
                end
                assert (uart_tx)
                    else begin
                        $fatal(1,"Bad UART stop bit");
                    end
                received.push_back(value);
            end
        end
        task automatic send_byte(input byte unsigned value);
            @(negedge clk);
            uart_rx=0;
            repeat (BIT_DIV) begin
                @(negedge clk);
            end

            for (int bit_index=0;bit_index<8;bit_index++) begin
                uart_rx=value[bit_index];
                repeat (BIT_DIV) begin
                    @(negedge clk);
                end
            end
            uart_rx=1;
            repeat (BIT_DIV) begin
                @(negedge clk);
            end
        endtask
        task automatic expect_byte(input byte unsigned expected);
            int ticks=0;
            byte unsigned got;
            // 1000000 CPU clocks is at least 20 ms, above the ROM's 1 ms receive timeout
            // and the CRC check that follows the last byte, about 800 clocks per byte on SERV.
            while (received.size()==0 && ticks<1000000) begin
                @(negedge clk);
                ticks++;
            end
            assert (received.size()!=0)
                else begin
                    $fatal(1,"UART response timed out waiting for %x",expected);
                end
            got=received.pop_front();
            assert (got==expected)
                else begin
                    $fatal(1,"UART got %x expected %x",got,expected);
                end
        endtask
        task automatic send_word(input logic [31:0] value);
            for (int i=0;i<4;i++) begin
                send_byte(value[8*i+:8]);
            end
        endtask
        function automatic logic [31:0] corrupt_crc(input int altered, input byte unsigned mask);
            logic [31:0] crc;
            byte unsigned value;
            // Reflected CRC-32 uses polynomial 0xedb88320, all-ones seed and final complement.
            crc = '1;
            for (int i=0; i<len_a; i++) begin
                value = image_a[i] ^ (i==altered ? mask : 8'h00);
                crc ^= {24'b0,value};
                for (int bit_index=0; bit_index<8; bit_index++) begin
                    crc = (crc >> 1) ^ (crc[0] ? 32'hedb88320 : 32'b0);
                end
            end
            return ~crc;
        endfunction
        task automatic sync_loader;
            send_byte("P");
            send_byte("R");
            send_byte("S");
            send_byte("M");
            expect_byte("P");
            expect_byte("B");
            expect_byte("L");
            expect_byte("3");
        endtask
        task automatic reset_cpu;
            @(negedge clk);
            n_rst=0;
            uart_rx=1;
            repeat (8) begin
                @(negedge clk);
            end

            n_rst=1;
            // The ROM sets the UART divider before it can receive. The wait covers
            // 400 instructions at 50 clocks each, the pace of a bit-serial core.
            repeat (20000) begin
                @(negedge clk);
            end
        endtask
        initial begin
            debug_bus.valid = 1'b0;
            debug_bus.operation = memory_bus_pkg::MEMORY_READ;
            debug_bus.address = '0;
            debug_bus.write_data = '0;
            debug_bus.byte_enable = '0;
            if (!$value$plusargs("APP_A=%s",file_a) || !$value$plusargs("APP_B=%s",file_b) ||
                !$value$plusargs("LEN_A=%d",len_a) || !$value$plusargs("LEN_B=%d",len_b) ||
                !$value$plusargs("CRC_A=%h",crc_a) || !$value$plusargs("CRC_B=%h",crc_b)) begin
                $fatal(1,"Application args required");
            end
            $readmemh(file_a,image_a);
            $readmemh(file_b,image_b);
            reset_cpu();
            // The loader drops the partial match "PRP" and accepts the following PRSM.
            send_byte("P");
            send_byte("R");
            send_byte("P");
            // The ROM ABI reserves stacks above the application area, so an
            // installed-RAM-sized payload and zero length are rejected.
            sync_loader();
            send_word(soc_config_pkg::RAM_BYTES);
            send_word(0);
            expect_byte("L");
            sync_loader();
            send_word(0);
            send_word(0);
            expect_byte("L");
            // A header cut short after five bytes times out; the loader then
            // accepts a fresh handshake.
            sync_loader();
            send_word(100);
            send_byte(0);
            expect_byte("E");
            // A payload stalled after one of 100 bytes times out.
            sync_loader();
            send_word(100);
            send_word(0);
            expect_byte("H");
            send_byte(42);
            expect_byte("E");
            // A bad CRC is rejected and the otherwise valid application never runs.
            sync_loader();
            send_word(len_a);
            send_word(crc_a^1);
            expect_byte("H");
            for (int i=0;i<len_a;i++) begin
                send_byte(image_a[i]);
            end

            expect_byte("C");
            // The length must allow all header words before ROM accepts a payload.
            sync_loader();
            send_word(4 * APP_HEADER_WORDS - 1);
            send_word(0);
            expect_byte("L");
            // Trial 0 sends PRM3 magic. Trials 1..8 flip bit 0 of image_end,
            // bss_start, bss_end, stack_bottom, entry, timer, software and
            // dispatcher words, respectively. Every trial sends the matching CRC.
            for (int trial=0; trial<APP_HEADER_WORDS; trial++) begin
                int altered = trial == 0 ? 3 : trial * 4;
                byte unsigned mask = trial == 0 ? ("4" ^ "3") : 8'h01;
                sync_loader();
                send_word(len_a);
                send_word(corrupt_crc(altered, mask));
                expect_byte("H");
                for (int i=0;i<len_a;i++) begin
                    send_byte(image_a[i] ^ (i==altered ? mask : 8'h00));
                end

                expect_byte("L");
            end
            // Retry without reset; 'A' comes from the uploaded application.
            sync_loader();
            send_word(len_a);
            send_word(crc_a);
            expect_byte("H");
            for (int i=0;i<len_a;i++) begin
                send_byte(image_a[i]);
            end

            expect_byte("K");
            expect_byte("A");
            // Reset into the loader and interrupt a replacement after five bytes.
            // The loader clears the image magic before accepting replacement bytes.
            reset_cpu();
            sync_loader();
            send_word(len_b);
            send_word(crc_b);
            expect_byte("H");
            for (int i=0;i<5;i++) begin
                send_byte(image_b[i]);
            end

            expect_byte("E");
            restart_application=1;
            reset_cpu();
            // The restart reset rechecks the retained header, finds it invalid and
            // falls back to the loader. B reports cleared BSS that A had written.
            sync_loader();
            send_word(len_b);
            send_word(crc_b);
            expect_byte("H");
            for (int i=0;i<len_b;i++) begin
                send_byte(image_b[i]);
            end

            expect_byte("K");
            expect_byte("B");
            $display("PASS UART boot service: bounds, timeout, bad CRC/retry, interrupted replacement/restart, program A then B, initialized data and BSS; one unchanged ROM/system");
            $finish;
        end
        initial begin
            #1000000000; // 1 s of simulated time
            $fatal(1,"Loader integration timeout");
        end
