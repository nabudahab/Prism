// Serves blocking 64-bit RAM beats in mem_clk from a DDR3 BL8 transfer or
// the spare half of its read result. Connect the 100 MHz oscillator directly
// to ref_clk. cold_n_rst resets the PHY and its calibration. Hold request
// fields until the mem_complete edge.
// A mem_n_rst pulse, even one shorter than a mem_clk period, cancels the
// reply. CONFIRM discards a beat whose cancellation reaches it. Once the
// adapter advances to DATA or COMMAND, the native transfer drains before
// the adapter accepts work from the restarted SoC.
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

    // IDLE moves to CONFIRM on the edge after a capture, and CONFIRM drops a
    // beat that a reset cancelled. DATA reserves the write FIFO entry before
    // COMMAND issues its address. READ waits for the sole outstanding return.
    // REPLY occupies one clock edge even when the requester holds valid for an
    // identical next beat. A reset changes request inputs asynchronously, so
    // capture loads only response_wanted and the payload registers; state
    // follows registered signals.
    typedef enum logic [2:0] {IDLE, CONFIRM, DATA, COMMAND, READ, REPLY} state_t;
    state_t state;
    logic [24:0] burst_address;
    logic upper_half;
    logic is_write;
    logic [7:0] lanes;
    logic [63:0] payload;
    logic rejected;
    logic spare_valid;
    logic [25:0] spare_address; // 8-byte word address of the other half of a native read
    logic [63:0] spare_data;
    logic response_wanted; // captured beat whose completion the requester still awaits
    // reset_pending latches any low mem_n_rst and releases on the first
    // mem_clk edge that samples it high; it suppresses completion at once.
    // reset_active, its mem_clk-aligned copy, clears response_wanted and
    // blocks capture through the edge after that release.
    (* ASYNC_REG = "TRUE" *) logic reset_pending = 1'b1;
    (* ASYNC_REG = "TRUE" *) logic reset_active = 1'b1;
    wire capture = state == IDLE && !response_wanted && !reset_active && mem_valid && mem_ready;
    wire legal = mem_address[31:29] == 0 && mem_address[2:0] == 0;
    wire confirmed = state == CONFIRM && response_wanted && !reset_active;
    wire same_burst = burst_address == spare_address[25:1];
    wire spare_hit = spare_valid && same_burst && upper_half == spare_address[0];
    wire [15:0] write_mask = upper_half ? {~lanes, 8'hff} : {8'hff, ~lanes};
    // MiG addresses count x16 memory words. BL8 selects a 16-byte boundary.
    wire [28:0] app_addr = {1'b0, burst_address, 3'b000};
    wire [2:0] app_cmd = is_write ? 3'b000 : 3'b001;
    wire app_en = state == COMMAND;
    wire app_wdf_wren = state == DATA;

    assign mem_ready = calibrated && !ui_reset;
    assign mem_complete = state == REPLY && response_wanted && !reset_pending && !reset_active && mem_ready;
    assign mem_error = mem_complete && rejected;

    always_ff @(posedge mem_clk or negedge mem_n_rst) begin
        if (!mem_n_rst) begin
            reset_pending <= 1'b1;
        end
        else begin
            reset_pending <= 1'b0;
        end
    end

    always_ff @(posedge mem_clk) begin
        reset_active <= reset_pending;
    end

    // Reset takes priority over capture. The REPLY edge retires the beat
    // whether or not its completion was suppressed.
    always_ff @(posedge mem_clk) begin
        if (ui_reset || reset_active || state == REPLY) begin
            response_wanted <= 1'b0;
        end
        else if (capture) begin
            response_wanted <= 1'b1;
        end
    end

    // The RAM port serializes every hart, write-back and DMA beat here. A
    // write to either half invalidates before native issue, including a masked
    // write or one that drains through reset. MiG strict ordering makes the
    // next native read see those writes. Cancelled reads cannot seed the spare.
    always_ff @(posedge mem_clk) begin
        if (!mem_ready || reset_pending || reset_active ||
            (confirmed && (rejected || (is_write && same_burst)))) begin
            spare_valid <= 1'b0;
        end
        else if (state == READ && read_valid && response_wanted) begin
            spare_valid <= 1'b1;
            spare_address <= {burst_address, !upper_half};
            spare_data <= upper_half ? read_data[63:0] : read_data[127:64];
        end
    end

    always_ff @(posedge mem_clk) begin
        if (ui_reset) begin
            state <= IDLE;
        end
        else begin
            case (state)
                IDLE: begin
                    if (response_wanted) begin
                        state <= CONFIRM;
                    end
                    else if (capture) begin
                        burst_address <= mem_address[28:4];
                        upper_half <= mem_address[3];
                        is_write <= mem_write;
                        lanes <= mem_byte_enable;
                        payload <= mem_write_data;
                        rejected <= !legal;
                    end
                end

                // reset_active sampled reset_pending one edge after capture,
                // so a reset that coincided with the capture edge discards
                // the beat before any part of its payload reaches either
                // native FIFO.
                CONFIRM: begin
                    if (!response_wanted || reset_active) begin
                        state <= IDLE;
                    end
                    else if (rejected) begin
                        state <= REPLY;
                    end
                    else if (is_write) begin
                        state <= DATA;
                    end
                    else if (spare_hit) begin
                        mem_read_data <= spare_data;
                        state <= REPLY;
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
    // Simulation takes this native-port model from tb/mig_app_model.sv.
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
