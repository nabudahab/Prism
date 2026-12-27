// Drives classic Wishbone replies at randomized latency. Checks byte masks in
// both halves, native read reuse, serialized requester writes, address and
// Wishbone errors, and reset cancellation while the captured cycle drains.
// Run: make sim source/platform/nexys_video/litedram/component.toml BENCH=litedram_port_tb
module litedram_port_tb;
    bit clk;
    logic controller_n_rst;
    logic mem_n_rst;
    logic mem_valid;
    logic mem_write;
    logic [31:0] mem_address;
    logic [7:0] mem_byte_enable;
    logic [63:0] mem_write_data;
    logic mem_complete;
    logic mem_error;
    logic [63:0] mem_read_data;
    logic cycle;
    logic write;
    logic [24:0] address;
    logic [15:0] lanes;
    logic [127:0] data;
    logic ack;
    logic error;
    logic [127:0] result;
    litedram_port dut (.*);

    localparam logic [63:0] LOW = 64'h0123_4567_89ab_cdef;
    localparam logic [63:0] HIGH = 64'hfedc_ba98_7654_3210;
    localparam logic [127:0] BURST = {HIGH, LOW};

    always #5 clk = !clk;

    task automatic tick;
        @(posedge clk);
        #1;
    endtask

    task automatic request(input bit wr, input bit [31:0] offset, input bit [7:0] mask = '1,
                           input bit [63:0] payload = '0);
        mem_valid = 1;
        mem_write = wr;
        mem_address = offset;
        mem_byte_enable = mask;
        mem_write_data = payload;
        tick();
    endtask

    task automatic native_reply(input bit [127:0] burst, input bit failed = 0, input bit cancelled = 0);
        repeat ($urandom_range(0, 7)) begin
            assert (cycle && !mem_complete) else $fatal(1, "missing or early Wishbone cycle at %h", mem_address);
            tick();
        end
        assert (cycle && !mem_complete) else $fatal(1, "missing or early Wishbone cycle at %h", mem_address);
        result = burst;
        error = failed;
        ack = !failed;
        #1;
        assert (mem_complete == !cancelled && mem_error == (failed && !cancelled))
            else $fatal(1, "Wishbone reply at %h, error=%b cancelled=%b", mem_address, failed, cancelled);
        if (!write && !failed && !cancelled) begin
            assert (mem_read_data == (mem_address[3] ? burst[127:64] : burst[63:0]))
                else $fatal(1, "wrong native half at %h: %h", mem_address, mem_read_data);
        end
        tick();
        ack = 0;
        error = 0;
        assert (!cycle && !mem_complete) else $fatal(1, "duplicate Wishbone cycle at %h", mem_address);
    endtask

    task automatic native_read(input bit [31:0] offset, input bit [127:0] burst = BURST,
                               input bit failed = 0);
        request(0, offset);
        assert (cycle && !write && address == offset[28:4])
            else $fatal(1, "expected native read at %h", offset);
        native_reply(burst, failed);
    endtask

    task automatic native_write(input bit [31:0] offset, input bit [7:0] mask, input bit [63:0] payload);
        bit [15:0] expected_lanes;
        expected_lanes = offset[3] ? {mask, 8'b0} : {8'b0, mask};
        request(1, offset, mask, payload);
        assert (cycle && write && address == offset[28:4] && lanes == expected_lanes &&
                (offset[3] ? data[127:64] : data[63:0]) == payload)
            else $fatal(1, "wrong Wishbone write at %h mask=%h", offset, mask);
        native_reply('0);
    endtask

    task automatic local_read(input bit [31:0] offset, input bit [63:0] expected, input bit failed = 0);
        request(0, offset);
        assert (!cycle && mem_complete && mem_error == failed && (failed || mem_read_data == expected))
            else $fatal(1, "wrong local reply at %h, observed %h", offset, mem_read_data);
        tick();
        assert (!cycle && !mem_complete) else $fatal(1, "duplicate local reply at %h", offset);
    endtask

    initial begin
        controller_n_rst = 0;
        mem_n_rst = 0;
        mem_valid = 0;
        ack = 0;
        error = 0;
        tick();
        controller_n_rst = 1;
        mem_n_rst = 1;

        for (int mask = 0; mask < 256; mask++) begin
            native_write(32'h1fff_fff0, 8'(mask), LOW);
            native_write(32'h1fff_fff8, 8'(mask), HIGH);
        end

        // Adjacent beats share a burst in either order. A strided access with
        // the same half selector still needs its own native read.
        native_read(0);
        native_read(0);
        local_read(8, HIGH);
        local_read(8, HIGH);
        native_read(32'h8008, ~BURST);
        local_read(32'h8000, ~LOW);
        native_read(32'h1fff_fff8);
        local_read(32'h1fff_fff0, LOW);

        // A hart reads, DMA writes a byte to its spare, and another hart reads.
        native_read(0);
        native_write(8, 8'h01, 64'hff);
        native_read(8, {64'hfedc_ba98_7654_32ff, LOW});
        local_read(0, LOW);
        native_write(8, 8'h80, 64'h1100_0000_0000_0000);
        native_read(0, {64'h11dc_ba98_7654_32ff, LOW});
        local_read(8, 64'h11dc_ba98_7654_32ff);

        local_read(32'h2000_0008, '0, 1);
        native_read(8);
        local_read(4, '0, 1);
        native_read(0);
        native_read(32'h10, ~BURST, 1);
        native_read(32'h18);
        native_read(8);
        request(1, 32'h10);
        native_reply('0, 1);
        native_read(0);

        mem_n_rst = 0;
        #1;
        mem_n_rst = 1;
        native_read(8);

        // A short pulse suppresses a delayed reply without interrupting the
        // Wishbone cycle or filling its spare for the restarted requester.
        request(0, 32'h20);
        mem_n_rst = 0;
        #1;
        mem_valid = 0;
        mem_n_rst = 1;
        tick();
        assert (address == 2) else $fatal(1, "cancel changed read address");
        native_reply(~BURST, 0, 1);
        native_read(32'h28);

        request(1, 32'h1fff_fff8, '1, HIGH);
        mem_n_rst = 0;
        #1;
        mem_n_rst = 1;
        mem_address = 8;
        mem_write_data = 0;
        mem_byte_enable = 0;
        mem_write = 0;
        tick();
        assert (cycle && write && address == '1 && lanes == 16'hff00 && data[127:64] == HIGH)
            else $fatal(1, "cancel redirected a write");
        native_reply('0, 0, 1);
        native_read(8);

        controller_n_rst = 0;
        tick();
        controller_n_rst = 1;
        native_read(0);

        mem_valid = 0;
        tick();
        assert (!cycle && !mem_complete) else $fatal(1, "idle");
        $display("PASS litedram_port_tb");
        $finish;
    end
endmodule
