`include "mmio_if.vh"

// UART: 8N1 transmitter and receiver with a one-byte receive holding register
// (no FIFO), attached directly to the peripheral bus (mmio_if.vh).
//
// Offset  Name         Access  Fields and side effects
// 0x00    TX           WO      [7:0] byte to send. Starts a frame and clears
//                              IRQ_PENDING.TX_COMPLETE. The write stalls (ready
//                              low) until the previous frame has finished.
//                              Reads return 0.
// 0x04    RX           RO      [7:0] received byte. Reading it clears RX_VALID.
// 0x08    STATUS       RO/W1C  [0] TX_READY (no frame in progress), [1] RX_VALID,
//                              [2] OVERRUN (W1C), [3] FRAME_ERROR (W1C).
//                              An error on the clearing edge keeps its bit set.
// 0x0C    DIVIDER      RW      [31:0] clk cycles per bit; values below 8 are
//                              stored as 8. Resets to RESET_DIVIDER.
// 0x10    IRQ_ENABLE   RW      [3:0] enables the matching IRQ_PENDING bit.
// 0x14    IRQ_PENDING  RO/W1C  [0] RX_VALID, [1] TX_COMPLETE (W1C),
//                              [2] OVERRUN (W1C), [3] FRAME_ERROR (W1C)
//
// IRQ_PENDING bits 0, 2 and 3 are the same flags as STATUS bits 1, 2 and 3.
// Registers are 32-bit words. Every register effect needs the word's byte 0
// enabled, except DIVIDER, which merges each enabled byte. Writes to read-only
// registers are ignored. An access that enables no bytes, spans two words, or
// addresses 0x18 or 0x1C completes with error and has no effect.
module uart #(
    // Reset value of DIVIDER. 868 = 100 MHz / 115200 baud (115207 baud, 0.006%
    // fast), the standard rate on the supplied 100 MHz peripheral clock.
    // Use at least 8.
    parameter int RESET_DIVIDER = 868
) (
    mmio_if.device bus, // clocked by bus.clk; bus.n_rst is the asynchronous active-low reset

    // Serial line, idle high: start bit, eight data bits LSB first, stop bit.
    input logic rx, // asynchronous; synchronized before use
    output logic tx,
    output logic irq, // level

    // DMA request levels (dma.sv). Completion removes the served unit; a
    // replacement RX byte keeps rx_request high for the next unit.
    output logic tx_request, // a TX write completes without waiting
    output logic rx_request // RX holds an unread byte
);
    typedef enum logic [1:0] {RX_IDLE, RX_START, RX_DATA, RX_STOP} rx_state_t;

    // Values of index (offset / 4) for the registers in the table above.
    localparam logic [2:0] TX = 3'd0;
    localparam logic [2:0] RX = 3'd1;
    localparam logic [2:0] STATUS = 3'd2;
    localparam logic [2:0] DIVIDER = 3'd3;
    localparam logic [2:0] IRQ_ENABLE = 3'd4;
    localparam logic [2:0] IRQ_PENDING = 3'd5;

    // Bus access, narrowed to one 32-bit register. The CPU is the requester:
    // bus.write = 1 for a store, 0 for a load.
    logic upper; // the access is to the upper word of the 64-bit beat
    logic [3:0] lanes; // byte enables within that word
    logic [2:0] index; // register number, offset / 4
    logic legal;
    logic request; // bus.valid for a legal access
    logic [31:0] write_data; // CPU to UART: the value being stored
    logic [31:0] read_data; // UART to CPU: the value returned to a load

    // Registers
    logic [31:0] divider;
    logic [3:0] irq_enable;
    logic [3:0] irq_pending;

    // Transmitter
    logic tx_busy;
    logic tx_done; // IRQ_PENDING.TX_COMPLETE
    logic [9:0] tx_shift; // {stop, data[7:0], start}, sent from bit 0
    logic [31:0] tx_count; // clk edges left in the current bit
    int tx_bits; // bits left in the frame

    // Receiver
    (* ASYNC_REG = "TRUE" *) logic [1:0] rx_sync; // two-flop synchronizer; rx_sync[1] is the usable level
    rx_state_t rx_state;
    logic [31:0] rx_count; // clk edges until the next sample point
    int rx_bits; // index of the next data bit
    logic [7:0] rx_shift; // byte being received
    logic [7:0] rx_byte; // holding register read through RX
    logic rx_valid;
    logic overrun; // a byte arrived while rx_byte was unread; that byte was dropped
    logic frame_error; // a stop bit sampled low

    // The bus delivers 8-byte-aligned beats. Offset +4 arrives at the same beat
    // address with byte_enable[7:4], so the enabled half selects the word.
    // Only address[4:0] is decoded: the upstream decoder must keep requests
    // inside this device's 24-byte window, or offset 0x20 aliases TX.
    assign upper = |bus.byte_enable[7:4];
    assign lanes = upper ? bus.byte_enable[7:4] : bus.byte_enable[3:0];
    assign index = {bus.address[4:3], upper};
    assign legal = (|lanes) && !(upper && |bus.byte_enable[3:0]) && bus.address[2:0] == 0 && index < 6;
    assign write_data = upper ? bus.write_data[63:32] : bus.write_data[31:0];

    // An illegal access completes with error, and gating request keeps it from
    // reaching any register.
    assign request = bus.valid && legal;
    assign bus.error = !legal;

    // Return the word in the half it was requested from.
    assign bus.read_data = upper ? {read_data, 32'b0} : {32'b0, read_data};

    // IRQ_PENDING reads the four event flags.
    // The transmitter and receiver below set them; bus writes only clear them.
    assign irq_pending = {frame_error, overrun, tx_done, rx_valid};

    // Events latch in IRQ_PENDING whether or not they are enabled; IRQ_ENABLE
    // only masks the output. irq is held low during reset.
    assign irq = |(irq_pending & irq_enable);

    assign tx = tx_busy ? tx_shift[0] : 1'b1;

    assign tx_request = !tx_busy;
    assign rx_request = rx_valid;

    // Only a TX write that arrives mid-frame waits. Every other access,
    // including an illegal one, completes in the cycle it is presented.
    assign bus.ready = !(request && bus.write && index == TX && lanes[0] && tx_busy);

    // Read multiplexer: index selects the register whose value drives
    // read_data. The CPU samples it when a load completes.
    always_comb begin
        case (index)
            TX: begin
                read_data = 0;
            end

            RX: begin
                read_data = {24'b0, rx_byte};
            end

            STATUS: begin
                read_data = {28'b0, frame_error, overrun, rx_valid, !tx_busy};
            end

            DIVIDER: begin
                read_data = divider;
            end

            IRQ_ENABLE: begin
                read_data = {28'b0, irq_enable};
            end

            IRQ_PENDING: begin
                read_data = {28'b0, irq_pending};
            end

            default: begin
                read_data = 0;
            end
        endcase
    end

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        // Reset idles TX (STATUS reads 1) and clears all receive, error and IRQ
        // state, including IRQ_ENABLE.
        if (!bus.n_rst) begin
            divider <= 32'(RESET_DIVIDER);
            tx_count <= 0;
            rx_count <= 0;
            tx_shift <= '1;
            rx_shift <= 0;
            rx_byte <= 0;
            rx_sync <= 3; // line idle, so the receiver sees no start bit after reset
            tx_busy <= 0;
            rx_valid <= 0;
            overrun <= 0;
            frame_error <= 0;
            tx_bits <= 0;
            rx_bits <= 0;
            rx_state <= RX_IDLE;
            irq_enable <= 0;
            tx_done <= 0;
        end
        else begin
            // Apply STATUS and IRQ_PENDING clears before the transmitter and
            // receiver set flags, so a simultaneous event keeps its bit set.
            if (request && bus.ready && bus.write && lanes[0] && (index == STATUS || index == IRQ_PENDING)) begin
                if (index == IRQ_PENDING && write_data[1]) begin
                    tx_done <= 0;
                end
                if (write_data[2]) begin
                    overrun <= 0;
                end
                if (write_data[3]) begin
                    frame_error <= 0;
                end
            end

            rx_sync <= {rx_sync[0], rx};

            // Transmitter: hold each bit for divider clk edges, then shift in
            // the next. A DIVIDER write mid-frame takes effect at the next bit.
            if (tx_busy) begin
                if (tx_count != 0) begin
                    tx_count <= tx_count - 1'b1;
                end
                else begin
                    tx_count <= divider - 1'b1;
                    tx_shift <= {1'b1, tx_shift[9:1]};
                    tx_bits <= tx_bits - 1;
                    // The stop bit has finished.
                    if (tx_bits == 1) begin
                        tx_busy <= 0;
                        tx_done <= 1;
                    end
                end
            end

            // Receiver: sample each bit once, near its center.
            case (rx_state)
                // A low level may be a start bit. Wait half a bit to reach
                // its center.
                RX_IDLE: begin
                    if (!rx_sync[1]) begin
                        rx_count <= (divider >> 1) - 1'b1;
                        rx_state <= RX_START;
                    end
                end

                // At the start bit's center: if the line is high again it was a
                // glitch, so return to idle. Otherwise the next sample is one
                // full bit later, at data bit 0's center.
                RX_START: begin
                    if (rx_count != 0) begin
                        rx_count <= rx_count - 1'b1;
                    end
                    else if (rx_sync[1]) begin
                        rx_state <= RX_IDLE;
                    end
                    else begin
                        rx_count <= divider - 1'b1;
                        rx_bits <= 0;
                        rx_state <= RX_DATA;
                    end
                end

                // Sample one data bit per bit period, LSB first.
                RX_DATA: begin
                    if (rx_count != 0) begin
                        rx_count <= rx_count - 1'b1;
                    end
                    else begin
                        rx_shift[rx_bits] <= rx_sync[1];
                        rx_count <= divider - 1'b1;
                        if (rx_bits == 7) begin
                            rx_state <= RX_STOP;
                        end
                        else begin
                            rx_bits <= rx_bits + 1;
                        end
                    end
                end

                // At the stop bit's center: deliver the byte and return to idle.
                // A low stop bit sets FRAME_ERROR, and the byte is still delivered.
                RX_STOP: begin
                    if (rx_count != 0) begin
                        rx_count <= rx_count - 1'b1;
                    end
                    else begin
                        rx_state <= RX_IDLE;
                        // If the holding byte is unread, keep it, drop the new
                        // one and set OVERRUN. An RX read on this same edge frees
                        // the holding register for the new byte.
                        if (rx_valid && !(request && bus.ready && !bus.write && index == RX && lanes[0])) begin
                            overrun <= 1;
                        end
                        else begin
                            rx_byte <= rx_shift;
                            rx_valid <= 1;
                        end
                        if (!rx_sync[1]) begin
                            frame_error <= 1;
                        end
                    end
                end
            endcase

            if (request && bus.ready) begin
                // Reading RX consumes the byte, unless a new byte lands in the
                // holding register on this same edge.
                if (!bus.write && index == RX && lanes[0] && !(rx_state == RX_STOP && rx_count == 0)) begin
                    rx_valid <= 0;
                end
                if (bus.write) begin
                    case (index)
                        // Load start bit, data and stop bit, and start sending.
                        TX: begin
                            if (lanes[0]) begin
                                tx_shift <= {1'b1, write_data[7:0], 1'b0};
                                tx_bits <= 10;
                                tx_count <= divider - 1'b1;
                                tx_busy <= 1;
                                tx_done <= 0;
                            end
                        end

                        // Merge the enabled bytes, storing at least 8.
                        DIVIDER: begin
                            logic [31:0] updated;
                            updated = divider;
                            for (int b = 0; b < 4; b++) begin
                                if (lanes[b]) begin
                                    updated[8*b +: 8] = write_data[8*b +: 8];
                                end
                            end
                            divider <= updated < 8 ? 8 : updated;
                        end

                        IRQ_ENABLE: begin
                            if (lanes[0]) begin
                                irq_enable <= write_data[3:0];
                            end
                        end

                        // RX is read-only. STATUS and IRQ_PENDING clears precede event detection.
                        default: begin
                        end
                    endcase
                end
            end
        end
    end
endmodule
