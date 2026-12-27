// Checks the board wrapper's calibration gate and 128-bit user port using a
// Wishbone memory model in place of the generated core. PHY training and pad
// timing require the FPGA. Warm reset preserves calibration and written data.
// Run: make sim source/platform/nexys_video/litedram/tb/simulation.toml
module nexys_video_litedram_tb;
    bit ref_clk;
    logic cold_n_rst;
    wire mem_clk;
    wire mem_ready;
    logic mem_n_rst;
    logic mem_valid;
    logic mem_write;
    logic [31:0] mem_address;
    logic [7:0] mem_byte_enable;
    logic [63:0] mem_write_data;
    wire mem_complete;
    wire mem_error;
    wire [63:0] mem_read_data;
    wire [14:0] ddram_a;
    wire [2:0] ddram_ba;
    wire ddram_cas_n;
    wire ddram_cke;
    wire ddram_clk_n;
    wire ddram_clk_p;
    wire [1:0] ddram_dm;
    wire [15:0] ddram_dq;
    wire [1:0] ddram_dqs_n;
    wire [1:0] ddram_dqs_p;
    wire ddram_odt;
    wire ddram_ras_n;
    wire ddram_reset_n;
    wire ddram_we_n;
    nexys_video_litedram dut (.*);

    always #5 ref_clk = !ref_clk;

    task automatic beat(input bit wr, input logic [7:0] mask, input logic [63:0] value);
        @(negedge mem_clk);
        mem_write = wr;
        mem_byte_enable = mask;
        mem_write_data = value;
        mem_valid = 1;
        do begin
            @(posedge mem_clk);
        end while (!mem_complete);
        assert (!mem_error && (wr || mem_read_data == value)) else $fatal(1, "data %h", mem_read_data);
        @(negedge mem_clk);
        mem_valid = 0;
    endtask

    initial begin
        cold_n_rst = 0;
        mem_n_rst = 0;
        mem_valid = 0;
        dut.core.locked = 0;
        dut.core.calibrated = 0;
        dut.core.failed = 0;
        repeat (3) @(negedge ref_clk);
        cold_n_rst = 1;
        dut.core.calibrated = 1;
        #1;
        assert (!mem_ready) else $fatal(1, "ready without lock");
        dut.core.calibrated = 0;
        dut.core.locked = 1;
        mem_n_rst = 1;
        mem_valid = 1;
        repeat (3) begin
            @(negedge mem_clk);
            assert (!mem_ready && !mem_complete && !dut.cycle)
                else $fatal(1, "request reached Wishbone before calibration");
        end
        mem_valid = 0;
        dut.core.calibrated = 1;
        dut.core.failed = 1;
        #1;
        assert (!mem_ready) else $fatal(1, "ready after calibration failed");
        dut.core.failed = 0;
        #1;
        assert (mem_ready) else $fatal(1, "calibrated");
        mem_address = 32'h1fff_fff8;
        beat(1, 8'hff, 64'h01234567_89abcdef);
        beat(1, 8'h55, 64'hffffffff_ffffffff);
        mem_n_rst = 0;
        repeat (3) @(posedge mem_clk);
        assert (mem_ready) else $fatal(1, "warm reset restarted calibration");
        mem_n_rst = 1;
        beat(0, 8'hff, 64'h01ff45ff_89ffcdff);
        $display("PASS nexys_video_litedram_tb");
        $finish;
    end

    initial begin
        #2000;
        $fatal(1, "timeout");
    end
endmodule
