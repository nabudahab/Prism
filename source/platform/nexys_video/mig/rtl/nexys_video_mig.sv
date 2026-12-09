// Translates one blocking 64-bit RAM beat in mem_clk to one masked DDR3 BL8
// transfer. Supply the buffered 100 MHz oscillator on ref_clk. cold_n_rst resets the
// PHY and its calibration. Hold request fields until the mem_complete edge.
// A warm mem_n_rst pulse discards the response to a captured beat. The
// controller drains an issued beat before accepting work from the restarted SoC.
module nexys_video_mig (
    input wire ref_clk,
    input wire cold_n_rst,
    input wire mem_n_rst,
    input wire mem_valid,
    input wire mem_write,
    input wire [31:0] mem_address,
    input wire [7:0] mem_byte_enable,
    input wire [63:0] mem_write_data,
    output wire mem_clk,
    output wire mem_ready,
    output wire mem_complete,
    output wire mem_error,
    output logic [63:0] mem_read_data,
    output wire [14:0] ddr3_addr,
    output wire [2:0] ddr3_ba,
    output wire ddr3_cas_n,
    output wire ddr3_ck_n,
    output wire ddr3_ck_p,
    output wire ddr3_cke,
    output wire ddr3_ras_n,
    output wire ddr3_reset_n,
    output wire ddr3_we_n,
    inout wire [15:0] ddr3_dq,
    inout wire [1:0] ddr3_dqs_n,
    inout wire [1:0] ddr3_dqs_p,
    output wire [1:0] ddr3_dm,
    output wire ddr3_odt
);
    wire ui_reset;
    wire calibrated;
    wire command_ready;
    wire data_ready;
    wire read_valid;
    wire [127:0] read_data;

    // DATA reserves the write FIFO entry before COMMAND issues its address.
    // READ waits for the sole outstanding return. REPLY occupies one clock
    // edge even when the requester holds valid for an identical next beat.
    typedef enum logic [2:0] {IDLE, CONFIRM, DATA, COMMAND, READ, REPLY} state_t;
    state_t state;
    logic [24:0] burst_address;
    logic upper_half;
    logic is_write;
    logic [7:0] lanes;
    logic [63:0] payload;
    logic rejected;
    logic response_wanted;
    wire capture = state == IDLE && mem_valid && mem_ready && mem_n_rst;
    wire legal = mem_address[31:29] == 0 && mem_address[2:0] == 0;
    wire [15:0] write_mask = upper_half ? {~lanes, 8'hff} : {8'hff, ~lanes};
    // MiG addresses count x16 memory words. BL8 selects a 16-byte boundary.
    wire [28:0] app_addr = {1'b0, burst_address, 3'b000};
    wire [2:0] app_cmd = is_write ? 3'b000 : 3'b001;
    wire app_en = state == COMMAND;
    wire app_wdf_wren = state == DATA;

    assign mem_ready = calibrated && !ui_reset;
    assign mem_complete = state == REPLY && response_wanted && mem_n_rst && mem_ready;
    assign mem_error = mem_complete && rejected;

    always_ff @(posedge mem_clk or negedge mem_n_rst) begin
        if (!mem_n_rst) begin
            response_wanted <= 1'b0;
        end
        else if (capture || ui_reset) begin
            response_wanted <= capture;
        end
    end

    always_ff @(posedge mem_clk) begin
        if (ui_reset) begin
            state <= IDLE;
        end
        else begin
            case (state)
                IDLE: begin
                    if (capture) begin
                        burst_address <= mem_address[28:4];
                        upper_half <= mem_address[3];
                        is_write <= mem_write;
                        lanes <= mem_byte_enable;
                        payload <= mem_write_data;
                        rejected <= !legal;
                        state <= CONFIRM;
                    end
                end

                // Warm reset may coincide with the edge sampling a request.
                // Its asynchronous clear invalidates that sample before any
                // part of the payload can reach either native FIFO.
                CONFIRM: begin
                    if (!response_wanted) begin
                        state <= IDLE;
                    end
                    else if (rejected) begin
                        state <= REPLY;
                    end
                    else if (is_write) begin
                        state <= DATA;
                    end
                    else begin
                        state <= COMMAND;
                    end
                end

                DATA: begin
                    if (data_ready) begin
                        state <= COMMAND;
                    end
                end

                COMMAND: begin
                    if (command_ready) begin
                        state <= is_write ? REPLY : READ;
                    end
                end

                READ: begin
                    if (read_valid) begin
                        mem_read_data <= upper_half ? read_data[127:64] : read_data[63:0];
                        state <= REPLY;
                    end
                end

                default: begin
                    state <= IDLE;
                end
            endcase
        end
    end

`ifdef SYNTHESIS
    wire feedback;
    wire ref_raw;
    wire ref_200;
    wire system_raw;
    wire system_160;
    wire locked;
    // The 800 MHz VCO supplies the 200 MHz IDELAY reference and the
    // 160 MHz MiG input. MiG clocks DDR at 320 MHz and mem_clk at 80 MHz.
    PLLE2_BASE #(.CLKIN1_PERIOD(10.0), .CLKFBOUT_MULT(8), .CLKOUT0_DIVIDE(4), .CLKOUT1_DIVIDE(5)) ref_pll (
        .CLKIN1(ref_clk), .RST(!cold_n_rst), .PWRDWN(1'b0),
        .CLKFBOUT(feedback), .CLKFBIN(feedback), .CLKOUT0(ref_raw), .CLKOUT1(system_raw), .LOCKED(locked)
    );
    BUFG ref_buffer (.I(ref_raw), .O(ref_200));
    BUFG system_buffer (.I(system_raw), .O(system_160));
    prism_mig_ip controller (
        .sys_clk_i(system_160), .clk_ref_i(ref_200), .sys_rst(cold_n_rst && locked),
        .ddr3_addr(ddr3_addr), .ddr3_ba(ddr3_ba), .ddr3_cas_n(ddr3_cas_n),
        .ddr3_ck_n(ddr3_ck_n), .ddr3_ck_p(ddr3_ck_p), .ddr3_cke(ddr3_cke),
        .ddr3_ras_n(ddr3_ras_n), .ddr3_reset_n(ddr3_reset_n), .ddr3_we_n(ddr3_we_n),
        .ddr3_dq(ddr3_dq), .ddr3_dqs_n(ddr3_dqs_n), .ddr3_dqs_p(ddr3_dqs_p),
        .ddr3_dm(ddr3_dm), .ddr3_odt(ddr3_odt),
        .app_sr_req(1'b0), .app_ref_req(1'b0), .app_zq_req(1'b0),
        .app_sr_active(), .app_ref_ack(), .app_zq_ack(), .app_rd_data_end(),
`else
    mig_app_model controller (
        .sys_rst(cold_n_rst),
`endif
        .ui_clk(mem_clk), .ui_clk_sync_rst(ui_reset), .init_calib_complete(calibrated),
        .app_addr(app_addr), .app_cmd(app_cmd), .app_en(app_en), .app_rdy(command_ready),
        .app_wdf_data({payload, payload}), .app_wdf_mask(write_mask),
        .app_wdf_wren(app_wdf_wren), .app_wdf_end(app_wdf_wren), .app_wdf_rdy(data_ready),
        .app_rd_data_valid(read_valid), .app_rd_data(read_data)
    );
endmodule
