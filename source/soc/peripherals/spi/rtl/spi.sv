`include "mmio_if.vh"

// Mode-0 SPI controller: DATA exchanges 8/9/10-bit frames; firmware composes
// single/quad transmit, receive and dummy phases with the segment registers.
// bus.clk clocks all state. Asynchronous active-low bus.n_rst aborts a transfer,
// releases CS and DQ, idles SCK low, clears payload/event/HOLD/enable state and
// restores DIVIDER=2, CONFIG.FRAME_BITS=8 and SEGMENT_LENGTH.CLOCKS=8.
//
// Offset Name             Access Fields and side effects
// 0x00   DATA             RW     [9:0] low frame payload, MSB first. Byte-0
//                                writes start a frame and clear COMPLETE;
//                                missing byte 1 supplies zero for bits 9:8.
//                                Reads return the completed frame; byte 0
//                                clears COMPLETE. Legal accesses wait for idle.
// 0x04   STATUS           RO     [0] BUSY (either engine), [1] RX_VALID (DATA
//                                frame completion).
// 0x08   DIVIDER          RW     [31:0] bus.clk edges per SCK half-period;
//                                byte merges, clamps zero to one. Writes affect
//                                subsequent reloads, using the pre-write value
//                                for a reload coincident with the write.
// 0x0c   CS_HOLD          RW     [0] ENABLE holds CS low between transfers.
// 0x10   IRQ_ENABLE       RW     [0] COMPLETE, [1] SEGMENT_COMPLETE enable irq.
// 0x14   IRQ_PENDING      RO/W1C [0] COMPLETE (=RX_VALID), [1] SEGMENT_COMPLETE.
//                                Completion wins simultaneous W1C; flags latch
//                                independently of IRQ_ENABLE.
// 0x18   CONFIG           RW     [3:0] FRAME_BITS accepts 8, 9 or 10. Other
//                                values retain the staged length.
// 0x1c   Reserved                Access completes with error.
// 0x20   SEGMENT_CONFIG   RW     [0] QUAD: 0=one lane, 1=four lanes;
//                                [2:1] DIRECTION: 0=TX, 1=RX, 2=dummy clocks;
//                                encoding 3 errors when byte 0 is enabled.
// 0x24   SEGMENT_LENGTH   RW     [15:0] CLOCKS; merges bytes 0 and 1. START
//                                accepts 1..32 single, 1..8 quad data clocks,
//                                or 1..65535 dummy clocks.
// 0x28   SEGMENT_TX       RW     [31:0] byte-merged staging word. START sends
//                                the low CLOCKS*(QUAD ? 4 : 1) bits MSB first.
// 0x2c   SEGMENT_RX       RO     [31:0] right-aligned completed RX; TX/dummy
//                                publish zero. Reads wait for either engine to
//                                idle; byte 0 clears SEGMENT_COMPLETE.
// 0x30   SEGMENT_COMMAND  WO     [0] START captures setup and clears only
//                                SEGMENT_COMPLETE. Busy or invalid CLOCKS
//                                errors; other writes do nothing. Reads zero.
// 0x34   SEGMENT_STATUS   RO     [0] BUSY (either engine), [1] COMPLETE.
// 0x38   CAPABILITIES     RO     [0] QSPI_SEGMENTS, [1] WIDTH1, [2] WIDTH4,
//                                [3] DUMMY; these implemented flags read 0xf.
//
// mmio_if.vh defines beat completion and request stability. The upstream
// decoder installs this 60-byte window at a 64-byte-aligned base; this module
// decodes address[5:0]. Empty masks, masks spanning both words, misaligned
// beats and reserved offsets error without bus side effects. Registers are
// 32 bits; byte 0 qualifies control/acknowledge effects, reserved bits read zero,
// and read-only writes are ignored. All SEGMENT_CONFIG/LENGTH/TX writes error
// while BUSY, including masks that select only ignored bytes.
//
// A start captures payload, width, direction and length; DIVIDER and CS_HOLD
// remain live. Rising SCK transitions sample inputs; falling transitions advance
// transmit data and the final falling transition completes the transfer. MISO
// serves DATA; single segment RX samples DQ1 and quad RX samples DQ[3:0]. Inputs
// meet bus.clk setup/hold at those sample edges. Connect split DQ through a
// platform pad adapter and meet the attached device's CS, turnaround and
// pad-pull requirements. See docs/qspi.md for firmware composition and physical
// timing obligations.
module spi (
    mmio_if.device bus,
    input logic miso, // DATA-frame receive input
    output logic mosi, // transmit MSB; never released, so RX/dummy segments show SEGMENT_TX bits
    output logic sck, // mode-0 clock, idle low
    output logic cs_n, // active low during a transfer or while CS_HOLD.ENABLE is set
    output logic irq, // enabled completion level, held low during reset
    input logic [3:0] qspi_dq_in, // resolved pad levels
    output logic [3:0] qspi_dq_out, // values driven where qspi_dq_oe is set
    output logic [3:0] qspi_dq_oe, // per-lane active-high drive enables

    // DMA request levels (dma.sv). Both engines share BUSY, and DATA accesses
    // wait while it is set, so neither request is high during a transfer.
    // A DATA write that starts a frame clears RX_VALID: for a full-duplex
    // stream, read each received frame before writing the next.
    output logic tx_request, // a DATA write starts a frame without waiting
    output logic rx_request // DATA holds a completed frame and reads without waiting
);
    // Values of index (offset / 4) for the registers in the table above. The
    // _WORD suffix keeps SEGMENT_TX and SEGMENT_RX free for segment_direction_t.
    localparam logic [3:0] DATA_WORD = 4'd0;
    localparam logic [3:0] STATUS_WORD = 4'd1;
    localparam logic [3:0] DIVIDER_WORD = 4'd2;
    localparam logic [3:0] CS_HOLD_WORD = 4'd3;
    localparam logic [3:0] IRQ_ENABLE_WORD = 4'd4;
    localparam logic [3:0] IRQ_PENDING_WORD = 4'd5;
    localparam logic [3:0] CONFIG_WORD = 4'd6;
    localparam logic [3:0] SEGMENT_CONFIG_WORD = 4'd8;
    localparam logic [3:0] SEGMENT_LENGTH_WORD = 4'd9;
    localparam logic [3:0] SEGMENT_TX_WORD = 4'd10;
    localparam logic [3:0] SEGMENT_RX_WORD = 4'd11;
    localparam logic [3:0] SEGMENT_COMMAND_WORD = 4'd12;
    localparam logic [3:0] SEGMENT_STATUS_WORD = 4'd13;
    localparam logic [3:0] CAPABILITIES_WORD = 4'd14;

    logic upper; // selects the upper 32-bit word of the beat
    logic valid_lanes; // one nonempty, aligned decoded word
    logic [3:0] lanes; // byte enables within the selected word
    logic [3:0] index; // register number, offset / 4
    logic request; // a legal bus request
    logic [31:0] write_data; // CPU to device: the value being stored
    logic [31:0] read_data; // device to CPU: the value returned to a load

    logic [31:0] divider; // DIVIDER: clocks per half-period
    logic [31:0] counter; // countdown to the next SCK transition
    logic [9:0] transmit; // left-aligned frame shifted onto MOSI
    logic [9:0] receive; // MISO shift register
    logic [9:0] received; // completed frame returned through DATA
    logic [9:0] payload; // enabled DATA payload at frame start
    logic [3:0] frame_bits; // CONFIG.FRAME_BITS for the next frame
    logic [3:0] bits_left; // captured frame length, decremented per falling SCK
    logic busy; // shared ownership of the serial clock engine
    logic rx_valid; // STATUS.RX_VALID and IRQ_PENDING.COMPLETE
    logic cs_hold; // CS_HOLD.ENABLE holds CS between transfers
    logic [1:0] irq_enable;

    typedef enum logic [1:0] {SEGMENT_TX, SEGMENT_RX, SEGMENT_DUMMY} segment_direction_t;
    // Setup is writable while idle; START copies it into the active transfer.
    logic segment_quad;
    segment_direction_t segment_direction;
    logic [15:0] segment_length;
    logic [31:0] segment_tx;
    logic [31:0] segment_rx;
    logic segment_done; // latched SEGMENT_COMPLETE, independent of RX_VALID
    logic segment_active; // selects segment state while BUSY
    logic active_quad; // captured lane width
    segment_direction_t active_direction; // captured pin direction
    logic [15:0] cycles_left; // falling SCK transitions remaining
    logic [31:0] segment_transmit;
    logic [31:0] segment_receive;
    logic [5:0] segment_bits; // START alignment in payload bits; dummy ignores it
    logic segment_length_valid;
    logic segment_start;
    logic segment_write;
    logic operation_error;

    // Byte enables choose offset +4 within an aligned beat. The decoder
    // bounds the full address; these low six bits select a register.
    assign upper = |bus.byte_enable[7:4];
    assign lanes = upper ? bus.byte_enable[7:4] : bus.byte_enable[3:0];
    assign valid_lanes = (|lanes) && !(upper && |bus.byte_enable[3:0]) &&
        bus.address[2:0] == 0 && index != 7 && index < 15;
    assign index = {bus.address[5:3], upper};
    assign write_data = upper ? bus.write_data[63:32] : bus.write_data[31:0];
    // A 32-bit staging word holds 32 single-lane or eight quad data cycles;
    // dummy transfers use only the cycle counter.
    assign segment_length_valid = segment_length != 0 &&
        (segment_direction == SEGMENT_DUMMY ||
        (segment_quad ? segment_length <= 16'd8 : segment_length <= 16'd32));
    assign segment_bits = segment_quad ? {segment_length[3:0], 2'b0} : segment_length[5:0];
    assign segment_start = bus.write && index == SEGMENT_COMMAND_WORD && lanes[0] && write_data[0];
    assign segment_write = bus.write && (index == SEGMENT_CONFIG_WORD || index == SEGMENT_LENGTH_WORD || index == SEGMENT_TX_WORD);
    assign operation_error = (segment_write && busy) ||
        (bus.write && index == SEGMENT_CONFIG_WORD && lanes[0] && write_data[2:1] == 2'b11) ||
        (segment_start && (busy || !segment_length_valid));
    assign bus.error = !valid_lanes || operation_error;
    assign bus.read_data = upper ? {read_data, 32'b0} : {32'b0, read_data};
    // Gate rejected requests before they can consume DATA or change registers.
    assign request = bus.valid && valid_lanes && !operation_error;

    assign irq = |(irq_enable & {segment_done, rx_valid});
    assign tx_request = !busy;
    assign rx_request = rx_valid && !busy;
    assign payload = {lanes[1] ? write_data[9:8] : 2'b0, write_data[7:0]};
    assign mosi = segment_active ? segment_transmit[31] : transmit[9];
    assign cs_n = !(cs_hold || busy);
    // DATA accesses and SEGMENT_RX reads presented while BUSY wait until the
    // edge after completion. Every other access, including an illegal one,
    // completes in the cycle it is presented.
    assign bus.ready = !(request && busy && (index == DATA_WORD || (!bus.write && index == SEGMENT_RX_WORD)));

    // DATA frames drive DQ0; TX segments drive DQ0 or all four lanes. RX,
    // dummy, idle and reset release every lane, even while CS_HOLD keeps CS
    // asserted. qspi_dq_out is meaningful only where qspi_dq_oe is set.
    always_comb begin
        qspi_dq_out = {3'b0, transmit[9]};
        qspi_dq_oe = 4'b0;
        if (segment_active) begin
            if (active_quad) begin
                qspi_dq_out = segment_transmit[31:28];
            end
            else begin
                qspi_dq_out = {3'b0, segment_transmit[31]};
            end
        end
        if (busy) begin
            if (!segment_active) begin
                qspi_dq_oe = 4'b0001;
            end
            else if (active_direction == SEGMENT_TX) begin
                qspi_dq_oe = active_quad ? 4'b1111 : 4'b0001;
            end
        end
    end

    always_comb begin
        case (index)
            // DATA retains the completed payload after RX_VALID is acknowledged.
            DATA_WORD: begin
                read_data = {22'b0, received};
            end

            // BUSY covers either engine; RX_VALID belongs to DATA completion.
            STATUS_WORD: begin
                read_data = {30'b0, rx_valid, busy};
            end

            DIVIDER_WORD: begin
                read_data = divider;
            end

            CS_HOLD_WORD: begin
                read_data = {31'b0, cs_hold};
            end

            IRQ_ENABLE_WORD: begin
                read_data = {30'b0, irq_enable};
            end

            IRQ_PENDING_WORD: begin
                read_data = {30'b0, segment_done, rx_valid};
            end

            CONFIG_WORD: begin
                read_data = {28'b0, frame_bits};
            end

            SEGMENT_CONFIG_WORD: begin
                read_data = {29'b0, segment_direction, segment_quad};
            end

            SEGMENT_LENGTH_WORD: begin
                read_data = {16'b0, segment_length};
            end

            SEGMENT_TX_WORD: begin
                read_data = segment_tx;
            end

            SEGMENT_RX_WORD: begin
                read_data = segment_rx;
            end

            SEGMENT_STATUS_WORD: begin
                read_data = {30'b0, segment_done, busy};
            end

            CAPABILITIES_WORD: begin
                read_data = 32'h0000000f; // QSPI_SEGMENTS | WIDTH1 | WIDTH4 | DUMMY
            end

            // SEGMENT_COMMAND reads zero; reserved offsets also assert bus.error.
            default: begin
                read_data = 0;
            end
        endcase
    end

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            divider <= 2;
            counter <= 0;
            transmit <= 0;
            receive <= 0;
            received <= 0;
            busy <= 0;
            rx_valid <= 0;
            cs_hold <= 0;
            sck <= 0;
            bits_left <= 0;
            irq_enable <= 0;
            frame_bits <= 4'd8;
            segment_quad <= 0;
            segment_direction <= SEGMENT_TX;
            segment_length <= 16'd8;
            segment_tx <= 0;
            segment_rx <= 0;
            segment_done <= 0;
            segment_active <= 0;
            active_quad <= 0;
            active_direction <= SEGMENT_TX;
            cycles_left <= 0;
            segment_transmit <= 0;
            segment_receive <= 0;
        end
        else begin
            // W1C runs before the engine so either completion wins on this edge.
            if (request && bus.ready && bus.write && index == IRQ_PENDING_WORD && lanes[0] && write_data[0]) begin
                rx_valid <= 0;
            end
            if (request && bus.ready && bus.write && index == IRQ_PENDING_WORD && lanes[0] && write_data[1]) begin
                segment_done <= 0;
            end

            // BUSY runs one engine. Old SCK=0 selects sampling; old SCK=1
            // selects advance/completion. Each reload uses the current divider,
            // before any register write accepted on this same bus.clk edge.
            if (busy) begin
                if (counter != 0) begin
                    counter <= counter - 1'b1;
                end
                else begin
                    counter <= divider - 1'b1;
                    sck <= !sck;
                    if (segment_active) begin
                        if (!sck) begin
                            if (active_direction == SEGMENT_RX) begin
                                if (active_quad) begin
                                    segment_receive <= {segment_receive[27:0], qspi_dq_in};
                                end
                                else begin
                                    segment_receive <= {segment_receive[30:0], qspi_dq_in[1]};
                                end
                            end
                        end
                        // The preceding rising transition has already captured
                        // the final bit/nibble before this falling completion.
                        else if (cycles_left == 1) begin
                            busy <= 0;
                            sck <= 0;
                            segment_active <= 0;
                            segment_rx <= segment_receive;
                            segment_done <= 1;
                        end
                        else begin
                            cycles_left <= cycles_left - 1'b1;
                            segment_transmit <= segment_transmit << (active_quad ? 3'd4 : 3'd1);
                        end
                    end
                    else if (!sck) begin
                        receive <= {receive[8:0], miso};
                    end
                    else if (bits_left == 1) begin
                        busy <= 0;
                        sck <= 0;
                        received <= receive;
                        rx_valid <= 1;
                    end
                    else begin
                        bits_left <= bits_left - 1;
                        transmit <= transmit << 1;
                    end
                end
            end

            // Stalled DATA accesses and SEGMENT_RX reads resume on the bus.clk
            // edge after completion. Byte 0 consumes only its own event flag.
            if (request && bus.ready) begin
                if (!bus.write && index == DATA_WORD && lanes[0]) begin
                    rx_valid <= 0;
                end
                if (!bus.write && index == SEGMENT_RX_WORD && lanes[0]) begin
                    segment_done <= 0;
                end
                if (bus.write) begin
                    case (index)
                        DATA_WORD: begin
                            if (lanes[0]) begin
                                // Left-align the selected low payload bits for MSB-first
                                // transmission. Length and payload stay private to this
                                // frame even when software changes CONFIG while busy.
                                transmit <= payload << (4'd10 - frame_bits);
                                receive <= 0;
                                bits_left <= frame_bits;
                                counter <= divider - 1'b1;
                                sck <= 0;
                                busy <= 1;
                                rx_valid <= 0;
                                segment_active <= 0;
                            end
                        end

                        // Partial divider writes merge bytes, then clamp zero to
                        // one. During a transfer they affect subsequent reloads,
                        // not the countdown already in progress.
                        DIVIDER_WORD: begin
                            logic [31:0] updated; // byte-merged DIVIDER candidate
                            updated = divider;
                            for (int b = 0; b < 4; b++) begin
                                if (lanes[b]) begin
                                    updated[8*b +: 8] = write_data[8*b +: 8];
                                end
                            end
                            divider <= updated == 0 ? 1 : updated;
                        end

                        CS_HOLD_WORD: begin
                            if (lanes[0]) begin
                                cs_hold <= write_data[0];
                            end
                        end

                        IRQ_ENABLE_WORD: begin
                            if (lanes[0]) begin
                                irq_enable <= write_data[1:0];
                            end
                        end

                        CONFIG_WORD: begin
                            if (lanes[0] && write_data[3:0] inside {4'd8, 4'd9, 4'd10}) begin
                                frame_bits <= write_data[3:0];
                            end
                        end

                        SEGMENT_CONFIG_WORD: begin
                            if (lanes[0]) begin
                                segment_quad <= write_data[0];
                                segment_direction <= segment_direction_t'(write_data[2:1]);
                            end
                        end

                        SEGMENT_LENGTH_WORD: begin
                            for (int b = 0; b < 2; b++) begin
                                if (lanes[b]) begin
                                    segment_length[8*b +: 8] <= write_data[8*b +: 8];
                                end
                            end
                        end

                        SEGMENT_TX_WORD: begin
                            for (int b = 0; b < 4; b++) begin
                                if (lanes[b]) begin
                                    segment_tx[8*b +: 8] <= write_data[8*b +: 8];
                                end
                            end
                        end

                        // Capture setup once. Left alignment exposes the first
                        // bit/nibble immediately, before the first SCK rise.
                        SEGMENT_COMMAND_WORD: begin
                            if (lanes[0] && write_data[0]) begin
                                segment_transmit <= segment_tx << (6'd32 - segment_bits);
                                segment_receive <= 0;
                                cycles_left <= segment_length;
                                active_quad <= segment_quad;
                                active_direction <= segment_direction;
                                counter <= divider - 1'b1;
                                sck <= 0;
                                busy <= 1;
                                segment_active <= 1;
                                segment_done <= 0;
                            end
                        end

                        default: begin
                        end
                    endcase
                end
            end
        end
    end
endmodule
