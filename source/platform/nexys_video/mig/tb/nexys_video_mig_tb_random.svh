// Run: make sim source/platform/nexys_video/mig/component.toml BENCH=nexys_video_mig_tb
    task automatic random_beats;
        localparam int WORDS = 256;
        localparam logic [31:0] BASE = 32'h0010_0000;
        bit [63:0] reference [WORDS];
        bit [63:0] data;
        bit [7:0] mask;
        bit [31:0] address;
        bit write_beat;
        bit illegal;
        int index;
        int before_writes;
        scenario = "random byte reference memory";
        index = 0;
        warm_reset();
        dut.controller.no_stalls = 0;
        dut.controller.random_timing = 1;
        for (int beat = 0; beat < 2400; beat++) begin
            // Mix local streams with jumps, and interrupt either with masked
            // stores or address errors. Zero masks still consume a write beat.
            if ($urandom_range(0, 3) != 0) begin
                index = (index + 1) % WORDS;
            end
            else begin
                index = int'($urandom_range(0, WORDS - 1));
            end
            write_beat = $urandom_range(0, 3) == 0;
            illegal = $urandom_range(0, 31) == 0;
            address = BASE + 8 * index;
            if (illegal) begin
                address |= 32'h2000_0000;
            end
            mask = 8'($urandom);
            data = {$urandom, $urandom};
            if (write_beat && !illegal) begin
                for (int lane = 0; lane < 8; lane++) begin
                    if (mask[lane]) begin
                        reference[index][lane*8 +: 8] = data[lane*8 +: 8];
                    end
                end
            end
            before_writes = write_commands;
            transfer(write_beat, address, mask, write_beat ? data : reference[index], illegal);
            assert (write_commands == before_writes + int'(write_beat && !illegal))
            else begin
                $fatal(1, "%s: beat %0d issued the wrong number of writes", scenario, beat);
            end
            if ($urandom_range(0, 3) == 0) begin
                repeat ($urandom_range(1, 5)) @(negedge mem_clk);
            end
        end
    endtask
