// Run: make sim source/platform/nexys_video/mig/component.toml BENCH=nexys_video_mig_tb
    localparam logic [31:0] STREAM_BASE = 32'h0000_1000;
    localparam logic [63:0] AHEAD_LOWER = 64'h1122_3344_5566_7788;
    localparam logic [63:0] AHEAD_UPPER = 64'h8877_6655_4433_2211;

    task automatic warm_reset;
        // Exercise the reset latch without a sampling edge inside the pulse.
        #1 mem_n_rst = 0;
        #1 mem_n_rst = 1;
        @(negedge mem_clk);
    endtask

    task automatic start_stream(input logic [31:0] base);
        int before_reads;
        warm_reset();
        before_reads = read_commands;
        transfer(0, base - 16, '1, 0);
        transfer(0, base, '1, 0);
        assert (read_commands == before_reads + 2)
        else begin
            $fatal(1, "%s: one advance issued an unrequested read", scenario);
        end
        transfer(0, base + 16, '1, 0);
        assert (read_commands == before_reads + 4 && last_native_read == base + 32)
        else begin
            $fatal(1, "%s: adjacent demanded bursts did not issue the next burst", scenario);
        end
    endtask

    task automatic await_ahead_return;
        wait (dut.read_valid);
        // Observe the read return after the adapter samples it.
        repeat (2) @(negedge mem_clk);
    endtask

    task automatic stall_through_calibration_loss(input bit write_data);
        do begin
            @(posedge mem_clk);
        end while (!(write_data ? dut.app_wdf_wren && !dut.data_ready : dut.app_en && !dut.command_ready));
        @(negedge mem_clk);
        dut.controller.calibration_lost = 1;
        repeat (3) @(negedge mem_clk);
        assert (!mem_ready && !dut.ui_reset)
        else begin
            $fatal(1, "%s: expected calibration loss with the native UI running", scenario);
        end
        dut.controller.calibration_lost = 0;
        dut.controller.block_commands = 0;
        dut.controller.block_write_data = 0;
    endtask

    task automatic read_ahead;
        int before_reads;
        int before_returns;
        dut.controller.random_timing = 0;
        dut.controller.no_stalls = 1;
        // Keep the ahead read outstanding through a following write reply.
        dut.controller.fixed_read_delay = 5'd20;
        transfer(1, STREAM_BASE + 32, '1, AHEAD_LOWER);
        transfer(1, STREAM_BASE + 40, '1, AHEAD_UPPER);
        transfer(1, STREAM_BASE + 128, '1, 64'h9182_7364_5546_3728);

        begin : calibration_strobes
            scenario = "stalled demand command through calibration loss";
            dut.controller.block_commands = 1;
            fork
                begin
                    transfer(0, STREAM_BASE + 128, '1, 64'h9182_7364_5546_3728);
                end
                begin
                    stall_through_calibration_loss(0);
                end
            join

            scenario = "stalled write data through calibration loss";
            dut.controller.block_write_data = 1;
            fork
                begin
                    transfer(1, STREAM_BASE + 128, 8'h01, 64'h37);
                end
                begin
                    stall_through_calibration_loss(1);
                end
            join
            transfer(0, STREAM_BASE + 128, '1, 64'h9182_7364_5546_3737);
            transfer(1, STREAM_BASE + 128, '1, 64'h9182_7364_5546_3728);
        end

        scenario = "read-ahead promotion";
        start_stream(STREAM_BASE);
        dut.controller.block_commands = 1;
        transfer(0, STREAM_BASE + 40, '1, AHEAD_UPPER);
        transfer(0, STREAM_BASE + 32, '1, AHEAD_LOWER);
        dut.controller.block_commands = 0;

        scenario = "buffered partial write";
        start_stream(STREAM_BASE);
        await_ahead_return();
        transfer(1, STREAM_BASE + 40, 8'h81, 64'h0000_0000_0000_00ff);
        read_beat(STREAM_BASE + 40, 64'h0077_6655_4433_22ff, 1);
        read_beat(STREAM_BASE + 32, AHEAD_LOWER, 0);

        scenario = "partial write ahead of return";
        start_stream(STREAM_BASE);
        before_returns = read_returns;
        transfer(1, STREAM_BASE + 32, 8'h03, 64'h0000_0000_0000_ba98);
        assert (read_returns == before_returns)
        else begin
            $fatal(1, "%s: accepted speculation delayed the write", scenario);
        end
        read_beat(STREAM_BASE + 32, 64'h1122_3344_5566_ba98, 1);

        begin : matching_write_on_return
            scenario = "matching write confirms on the speculative return";
            start_stream(STREAM_BASE);
            // Capture, advance to CONFIRM, then confirm on the return edge.
            wait (dut.controller.read_delay == 2);
            @(negedge mem_clk);
            fork
                begin
                    transfer(1, STREAM_BASE + 40, 8'h02, 64'haa00);
                end
                begin
                    repeat (3) @(posedge mem_clk);
                    assert (dut.confirmed && dut.is_write && dut.same_ahead &&
                        dut.ahead_inflight && dut.read_valid)
                    else begin
                        $fatal(1, "%s: write confirmation missed the return edge", scenario);
                    end
                end
            join
            transfer(0, STREAM_BASE + 40, '1, 64'h0077_6655_4433_aaff);
        end

        scenario = "demand behind wrong read-ahead";
        start_stream(STREAM_BASE);
        read_beat(STREAM_BASE + 128, 64'h9182_7364_5546_3728, 1);

        scenario = "warm reset drains an unrequested return";
        start_stream(STREAM_BASE);
        warm_reset();
        read_beat(STREAM_BASE + 128, 64'h9182_7364_5546_3728, 1);

        scenario = "warm reset discards matching read-ahead";
        start_stream(STREAM_BASE);
        warm_reset();
        read_beat(STREAM_BASE + 32, 64'h1122_3344_5566_ba98, 1);

        scenario = "calibration loss discards an outstanding prediction";
        start_stream(STREAM_BASE);
        dut.controller.calibration_lost = 1;
        repeat (4) @(negedge mem_clk);
        assert (!mem_ready)
        else begin
            $fatal(1, "%s: the controller stayed ready", scenario);
        end
        dut.controller.calibration_lost = 0;
        read_beat(STREAM_BASE + 32, 64'h1122_3344_5566_ba98, 1);

        scenario = "native reset flushes a pending return";
        start_stream(STREAM_BASE);
        cold_n_rst = 0;
        mem_n_rst = 0;
        repeat (4) @(negedge mem_clk);
        cold_n_rst = 1;
        wait (mem_ready);
        @(negedge mem_clk);
        mem_n_rst = 1;
        read_beat(STREAM_BASE + 128, 64'h9182_7364_5546_3728, 1);

        scenario = "address error discards read-ahead";
        start_stream(STREAM_BASE);
        await_ahead_return();
        transfer(0, 32'h2000_0000 + STREAM_BASE + 32, '1, 0, 1);
        read_beat(STREAM_BASE + 32, 64'h1122_3344_5566_ba98, 1);

        scenario = "last burst prevents wraparound";
        warm_reset();
        before_reads = read_commands;
        transfer(0, 32'h1fff_ffd0, '1, 0);
        transfer(0, 32'h1fff_ffe0, '1, 0);
        transfer(0, 32'h1fff_fff0, '1, 0);
        repeat (30) @(negedge mem_clk);
        assert (read_commands == before_reads + 3)
        else begin
            $fatal(1, "%s: a read issued beyond the final demand", scenario);
        end

        scenario = "strided pairs do not train";
        warm_reset();
        before_reads = read_commands;
        transfer(0, STREAM_BASE + 64, '1, 0);
        transfer(0, STREAM_BASE + 72, '1, 0);
        transfer(0, STREAM_BASE + 96, '1, 0);
        transfer(0, STREAM_BASE + 104, '1, 0);
        repeat (30) @(negedge mem_clk);
        assert (read_commands == before_reads + 2)
        else begin
            $fatal(1, "%s: the stride issued an unrequested read", scenario);
        end

        scenario = "waiting write takes the command slot";
        warm_reset();
        before_reads = read_commands;
        transfer(0, STREAM_BASE - 16, '1, 0);
        transfer(0, STREAM_BASE, '1, 0);
        fork
            begin
                transfer(0, STREAM_BASE + 16, '1, 0);
            end
            begin
                wait (read_commands == before_reads + 3);
                @(negedge mem_clk);
                dut.controller.block_commands = 1;
            end
        join
        dut.controller.block_commands = 0;
        transfer(1, STREAM_BASE + 32, 8'h01, 64'h0000_0000_0000_0021);
        assert (read_commands == before_reads + 3)
        else begin
            $fatal(1, "%s: a stalled prediction issued ahead of the write", scenario);
        end
        read_beat(STREAM_BASE + 32, 64'h1122_3344_5566_ba21, 1);
    endtask
