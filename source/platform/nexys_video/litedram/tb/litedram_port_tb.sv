// Drives classic Wishbone replies at variable latency. Checks all byte lanes,
// high address bits, identical requests, errors and a short warm reset during
// a write. The responder acks captured payloads independently of Prism reset.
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
    logic [25:0] address;
    logic [7:0] lanes;
    logic [63:0] data;
    logic ack;
    logic error;
    logic [63:0] result;
    litedram_port dut (.*);

    always #5 clk = !clk;

    task automatic tick;
        @(posedge clk);
        #1;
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
        mem_valid = 1;
        mem_write = 1;
        mem_address = 32'h1fff_fff8;
        mem_write_data = 64'h0123_4567_89ab_cdef;
        for (int mask = 0; mask < 256; mask++) begin
            mem_byte_enable = 8'(mask);
            tick();
            repeat (mask % 4 + 1) begin
                assert (cycle && write && address == '1 && data == mem_write_data &&
                        lanes == mem_byte_enable && !mem_complete) else $fatal(1, "write mask %h", mask);
                tick();
            end
            ack = 1;
            #1;
            assert (mem_complete && !mem_error) else $fatal(1, "write completion");
            tick();
            ack = 0;
            assert (!cycle) else $fatal(1, "duplicate write");
        end

        tick();
        mem_n_rst = 0;
        #1;
        mem_n_rst = 1;
        mem_address = 8;
        mem_write_data = 0;
        mem_byte_enable = 0;
        mem_write = 0;
        tick();
        assert (cycle && write && address == '1 && lanes == '1 &&
                data == 64'h0123_4567_89ab_cdef) else $fatal(1, "cancel redirected a write");
        ack = 1;
        #1;
        assert (!mem_complete) else $fatal(1, "stale completion");
        tick();
        ack = 0;
        repeat (2) begin
            tick();
            assert (cycle && !write && address == 1) else $fatal(1, "identical read");
            result = 64'hffeeddcc_bbaa9988;
            ack = 1;
            #1;
            assert (mem_complete && !mem_error && mem_read_data == result) else $fatal(1, "read response");
            tick();
            ack = 0;
        end
        tick();
        error = 1;
        #1;
        assert (mem_complete && mem_error) else $fatal(1, "error termination");
        tick();
        error = 0;
        mem_valid = 0;
        tick();
        assert (!cycle && !mem_complete) else $fatal(1, "idle");
        $display("PASS litedram_port_tb");
        $finish;
    end
endmodule
