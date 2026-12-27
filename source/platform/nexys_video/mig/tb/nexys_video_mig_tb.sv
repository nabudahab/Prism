`timescale 1ns/1ps

// The native-port model takes the generated MiG IP's place.
`include "mig_app_model.sv"

// Drive the board adapter through its blocking beat port. The native-port
// model delays calibration, separates command and data acceptance, and delays
// read returns. Check blocking beats and speculative reads through writes,
// resets, calibration loss, address rejection and the end of RAM. Check native
// command and write-data stability across stalls. Compare
// randomized beats against byte-wise reference storage under native stalls.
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
    int write_commands;
    int read_returns;
    int completions;
    logic [31:0] last_native_read;
    bit command_stalled;
    bit write_data_stalled;
    logic [31:0] stalled_command;
    logic [144:0] stalled_write_data;
    wire [31:0] native_command = {dut.app_addr, dut.app_cmd};
    wire [144:0] native_write_data = {dut.controller.app_wdf_data,
        dut.controller.app_wdf_mask, dut.controller.app_wdf_end};
    string scenario = "blocking beats";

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
        assert (mem_ready || !(dut.issue_ahead || mem_complete))
        else begin
            $fatal(1, "%s: speculative command or response while uncalibrated", scenario);
        end
        if (!dut.ui_reset) begin
            if (command_stalled) begin
                assert (dut.app_en && native_command === stalled_command)
                else begin
                    $fatal(1, "%s: native command changed before acceptance", scenario);
                end
            end
            if (write_data_stalled) begin
                assert (dut.app_wdf_wren && native_write_data === stalled_write_data)
                else begin
                    $fatal(1, "%s: native write data changed before acceptance", scenario);
                end
            end
        end
        command_stalled <= !dut.ui_reset && dut.app_en && !dut.command_ready;
        write_data_stalled <= !dut.ui_reset && dut.app_wdf_wren && !dut.data_ready;
        stalled_command <= native_command;
        stalled_write_data <= native_write_data;
        if (dut.app_en && dut.command_ready) begin
            if (dut.app_cmd == 3'b001) begin
                read_commands <= read_commands + 1;
                last_native_read <= {3'b0, dut.app_addr[27:3], 4'b0};
            end
            else begin
                write_commands <= write_commands + 1;
            end
        end
        if (dut.read_valid) begin
            read_returns <= read_returns + 1;
        end
        if (mem_complete) begin
            assert (mem_valid && mem_n_rst)
            else begin
                $fatal(1, "%s: unsolicited completion", scenario);
            end
            completions <= completions + 1;
        end
    end

    task automatic transfer(input bit wr, input bit [31:0] address,
                            input bit [7:0] lanes, input bit [63:0] data,
                            input bit error_expected = 0);
        int waited;
        int completed_before;
        waited = 0;
        completed_before = completions;
        mem_valid = 1;
        mem_write = wr;
        mem_address = address;
        mem_byte_enable = lanes;
        mem_write_data = data;
        do begin
            @(posedge mem_clk);
            waited++;
            assert (waited < 160)
            else begin
                $fatal(1, "%s: beat at %h exceeded 160 edges", scenario, address);
            end
        end while (!mem_complete);
        if (mem_error != error_expected || (!wr && !mem_error && mem_read_data !== data)) begin
            $fatal(1, "%s: address=%h expected=%h observed=%h error=%b",
                scenario, address, data, mem_read_data, mem_error);
        end
        @(negedge mem_clk);
        assert (completions == completed_before + 1)
        else begin
            $fatal(1, "%s: wrong completion count", scenario);
        end
        mem_valid = 0;
    endtask

    task automatic read_beat(input bit [31:0] address, input bit [63:0] data, input bit native_read);
        int before_read;
        before_read = read_commands;
        transfer(0, address, '1, data);
        assert (read_commands == before_read + int'(native_read) &&
            (!native_read || last_native_read == {address[31:4], 4'b0}))
        else begin
            $fatal(1, "%s: address=%h native reads=%0d expected=%0d last native address=%h",
                scenario, address, read_commands - before_read, native_read, last_native_read);
        end
    endtask

    `include "nexys_video_mig_tb_blocking.svh"
    `include "nexys_video_mig_tb_read_ahead.svh"
    `include "nexys_video_mig_tb_random.svh"

    initial begin
        repeat (3) @(negedge ref_clk);
        cold_n_rst = 1;
        mem_n_rst = 1;
        blocking_beats();
        read_ahead();
        random_beats();
        $display("PASS: nexys_video_mig_tb");
        $finish;
    end

    initial begin
        #10000000;
        $fatal(1, "DDR request timed out");
    end
endmodule
