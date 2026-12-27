// Native MiG port model for the board adapter. Calibration delays first use.
// Command and write FIFOs stall on different cycles. Storage is allocated per
// written BL8 burst and survives reset. Each accepted read returns one burst.
// nexys_video_mig_tb includes this file; synthesis instantiates the generated IP.
// Run: make sim source/platform/nexys_video/mig/component.toml BENCH=nexys_video_mig_tb
module mig_app_model (
    input logic sys_rst,
    output wire ui_clk,
    output wire ui_clk_sync_rst,
    output wire init_calib_complete,
    input logic [28:0] app_addr,
    input logic [2:0] app_cmd,
    input logic app_en,
    output wire app_rdy,
    input logic [127:0] app_wdf_data,
    input logic [15:0] app_wdf_mask,
    input logic app_wdf_wren,
    input logic app_wdf_end,
    output wire app_wdf_rdy,
    output logic app_rd_data_valid,
    output logic [127:0] app_rd_data
);
    timeunit 1ns;
    timeprecision 1ps;
    bit user_clock;
    logic [2:0] reset_pipe = '1;

    // The 4:1 user port completes one UI clock in 12.5 ns at DDR3-640.
    always #6.25 user_clock = !user_clock;
    always_ff @(posedge user_clock or negedge sys_rst) begin
        if (!sys_rst) begin
            reset_pipe <= '1;
        end
        else begin
            reset_pipe <= {reset_pipe[1:0], 1'b0};
        end
    end

    logic [127:0] storage [bit [25:0]];
    logic [127:0] write_data;
    logic [15:0] write_mask;
    logic write_pending;
    logic [2:0] phase;
    logic calibrated;
    logic [4:0] read_delay;
    bit random_timing;
    bit no_stalls;
    bit block_commands;
    bit block_write_data;
    bit calibration_lost;
    logic [4:0] fixed_read_delay = 5'd3;
    logic [1:0] timing;
    wire [25:0] burst = app_addr[28:3];

    assign ui_clk = user_clock;
    assign ui_clk_sync_rst = reset_pipe[2];
    assign init_calib_complete = calibrated && !calibration_lost;
    assign app_rdy = init_calib_complete && !block_commands &&
        (no_stalls || (random_timing ? timing[0] : phase[1:0] == 0));
    assign app_wdf_rdy = init_calib_complete && !write_pending && !block_write_data &&
        (no_stalls || (random_timing ? timing[1] : phase[1:0] == 2));

    always_ff @(posedge ui_clk) begin
        if (ui_clk_sync_rst) begin
            phase <= '0;
            calibrated <= 1'b0;
            write_pending <= 1'b0;
            read_delay <= '0;
            timing <= '0;
            app_rd_data_valid <= 1'b0;
        end
        else begin
            phase <= phase + 1'b1;
            calibrated <= calibrated || &phase;
            app_rd_data_valid <= read_delay == 1;
            if (read_delay != 0) begin
                read_delay <= read_delay - 1'b1;
            end
            if (random_timing) begin
                timing <= 2'($urandom);
            end
            if (app_wdf_wren && app_wdf_rdy) begin
                assert (app_wdf_end);
                write_data <= app_wdf_data;
                write_mask <= app_wdf_mask;
                write_pending <= 1'b1;
            end
            if (app_en && app_rdy) begin
                assert (app_addr[28] == 0 && app_addr[2:0] == 0);
                if (app_cmd == 0) begin
                    assert (write_pending);
                    write_pending <= 1'b0;
                end
                else begin
                    // A read may issue on the edge that samples its predecessor.
                    assert (app_cmd == 1 && read_delay == 0)
                    else begin
                        $fatal(1, "native read issued before the outstanding return drained");
                    end
                    read_delay <= random_timing ? 5'($urandom_range(1, 24)) : fixed_read_delay;
                    app_rd_data <= storage.exists(burst) != 0 ? storage[burst] : '0;
                end
            end
        end
    end

    // Storage takes blocking element writes in its own process. One command
    // is accepted per edge, so a write never shares an edge with a read.
    always_ff @(posedge ui_clk) begin
        if (!ui_clk_sync_rst && app_en && app_rdy && app_cmd == 0) begin
            if (storage.exists(burst) == 0) begin
                storage[burst] = '0;
            end
            for (int lane = 0; lane < 16; lane++) begin
                if (!write_mask[lane]) begin
                    storage[burst][8*lane +: 8] = write_data[8*lane +: 8];
                end
            end
        end
    end
endmodule
