// Run: make sim source/platform/nexys_video/mig/component.toml BENCH=nexys_video_mig_tb
    task automatic blocking_beats;
        dut.controller.random_timing = 1;
        transfer(1, 0, '1, 64'h0123456789abcdef);
        transfer(1, 8, '1, 64'hfeedbeefcafef00d);
        transfer(1, 8, 8'h96, 64'h1122334455667788);
        read_beat(8, 64'h11edbe44ca66770d, 1);
        read_beat(8, 64'h11edbe44ca66770d, 1);
        read_beat(0, 64'h0123456789abcdef, 0);
        read_beat(0, 64'h0123456789abcdef, 0);
        transfer(1, 32'h8000, '1, 64'h9753_2468_abcdef00);
        transfer(1, 32'h8008, '1, 64'h9753_2468_abcdef08);
        read_beat(0, 64'h0123456789abcdef, 0);
        read_beat(32'h8000, 64'h9753_2468_abcdef00, 1);
        read_beat(32'h8008, 64'h9753_2468_abcdef08, 0);
        transfer(1, 32'h1fff_fff8, '1, 64'h13579bdf2468ace0);
        read_beat(32'h1fff_fff8, 64'h13579bdf2468ace0, 1);
        read_beat(8, 64'h11edbe44ca66770d, 1);
        transfer(0, 32'h2000_0000, '1, 0, 1); // outside RAM, aliases the spare tag's low bits
        read_beat(0, 64'h0123456789abcdef, 1);
        transfer(1, 32'h2000_0000, '1, 0, 1);
        transfer(0, 2, '1, 0, 1);

        // Serialized beats from two harts and a DMA write use the same RAM port.
        read_beat(0, 64'h0123456789abcdef, 1);
        transfer(1, 8, 8'h01, 64'h00000000000000a5);
        read_beat(8, 64'h11edbe44ca6677a5, 1);
        transfer(1, 8, 8'h80, 64'hb600000000000000);
        read_beat(0, 64'h0123456789abcdef, 1);
        read_beat(8, 64'hb6edbe44ca6677a5, 0);

        // Even a subcycle warm reset drops a spare that is already valid.
        #1 mem_n_rst = 0;
        #1 mem_n_rst = 1;
        read_beat(8, 64'hb6edbe44ca6677a5, 1);

        // Cancel after the payload reaches the write FIFO, then read while the
        // captured write is draining through the two native FIFOs.
        mem_valid = 1;
        mem_write = 1;
        mem_address = 0;
        mem_byte_enable = '1;
        mem_write_data = 64'h0011223344556677;
        do begin
            @(posedge mem_clk);
        end while (!(dut.app_wdf_wren && dut.data_ready));
        @(negedge mem_clk);
        mem_n_rst = 0;
        mem_valid = 0;
        @(negedge mem_clk);
        mem_n_rst = 1;
        transfer(0, 32'h1fff_fff8, '1, 64'h13579bdf2468ace0);
        transfer(0, 0, '1, 64'h0011223344556677);

        // A read returning after reset must not complete its successor.
        dut.controller.random_timing = 0;
        mem_valid = 1;
        mem_write = 0;
        mem_address = 0;
        wait (dut.app_en && dut.command_ready);
        @(negedge mem_clk);
        mem_n_rst = 0;
        mem_valid = 0;
        @(negedge mem_clk);
        mem_n_rst = 1;
        read_beat(8, 64'hb6edbe44ca6677a5, 1);
        dut.controller.random_timing = 1;
        transfer(1, 0, 8'h81, 64'hff00000000000099);
        transfer(0, 0, '1, 64'hff11223344556699);

        // Withdrawal during the sampling edge discards the unissued write.
        mem_valid = 1;
        mem_write = 1;
        mem_address = 0;
        mem_write_data = '0;
        @(negedge mem_clk);
        mem_valid = 0;
        mem_n_rst = 0;
        @(negedge mem_clk);
        mem_n_rst = 1;
        transfer(0, 0, '1, 64'hff11223344556699);
    endtask
