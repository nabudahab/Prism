`timescale 1ns/1ps

// The native-port model takes the generated MiG IP's place.
`include "mig_app_model.sv"

// Drive the board adapter through its blocking beat port. The native-port
// model delays calibration, separates command and data acceptance, and delays
// read returns. Check native issue counts, the two read halves, byte masks,
// address errors and warm reset with work outstanding under variable timing.
// Run: make sim source/platform/nexys_video/mig/component.toml BENCH=nexys_video_mig_tb
module nexys_video_mig_tb;
    logic ref_clk = 1'b0;
    logic cold_n_rst = 1'b0;
    logic mem_n_rst = 1'b0;
    logic mem_valid = 1'b0;
    logic mem_write = 1'b0;
    logic [31:0] mem_address = '0;
    logic [7:0] mem_byte_enable = '0;
    logic [63:0] mem_write_data = '0;
    wire mem_clk;
    wire mem_complete;
    wire mem_ready;
    wire mem_error;
    wire [63:0] mem_read_data;
    int read_commands;

    always #5 ref_clk = !ref_clk;
    nexys_video_mig dut (
        .ref_clk, .cold_n_rst, .mem_clk, .mem_n_rst, .mem_ready,
        .mem_valid, .mem_write, .mem_address, .mem_byte_enable, .mem_write_data,
        .mem_complete, .mem_error, .mem_read_data,
        .ddr3_dq(), .ddr3_dqs_p(), .ddr3_dqs_n(), .ddr3_ck_p(), .ddr3_ck_n(),
        .ddr3_addr(), .ddr3_ba(), .ddr3_dm(), .ddr3_cas_n(), .ddr3_ras_n(),
        .ddr3_we_n(), .ddr3_reset_n(), .ddr3_odt(), .ddr3_cke()
    );

    always @(posedge mem_clk) begin
        assert (mem_ready || !(dut.app_en || dut.app_wdf_wren || mem_complete))
            else $fatal(1, "request reached MiG before calibration");
        if (dut.app_en && dut.command_ready && dut.app_cmd == 3'b001) begin
            read_commands <= read_commands + 1;
        end
    end

    task automatic transfer(input bit wr, input bit [31:0] address,
                            input bit [7:0] lanes, input bit [63:0] data,
                            input bit error_expected = 0);
        mem_valid = 1;
        mem_write = wr;
        mem_address = address;
        mem_byte_enable = lanes;
        mem_write_data = data;
        do begin
            @(posedge mem_clk);
        end while (!mem_complete);
        if (mem_error != error_expected || (!wr && !mem_error && mem_read_data !== data)) begin
            $fatal(1, "address=%h expected=%h observed=%h error=%b", address, data, mem_read_data, mem_error);
        end
        @(negedge mem_clk);
        mem_valid = 0;
    endtask

    task automatic read_beat(input bit [31:0] address, input bit [63:0] data, input bit native_read);
        int before_read;
        before_read = read_commands;
        transfer(0, address, '1, data);
        assert (read_commands == before_read + int'(native_read))
            else $fatal(1, "address=%h native reads=%0d expected=%0d", address, read_commands - before_read, native_read);
    endtask

    initial begin
        repeat (3) @(negedge ref_clk);
        cold_n_rst = 1;
        mem_n_rst = 1;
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
        $display("PASS: nexys_video_mig_tb");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "DDR request timed out");
    end
endmodule
