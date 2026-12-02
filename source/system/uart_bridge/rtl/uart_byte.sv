// Fixed-rate 8N1 bridge endpoint; DIVIDER >= 8 clk edges per bit (868 at
// 100 MHz gives about 115207 baud). Asynchronous active-low n_rst aborts frames.
// rx is asynchronous and passes through the rx_sync two-flop synchronizer.
// TX captures tx_data on tx_valid && tx_ready. At each stop bit's center,
// rx_valid (high stop bit) or rx_error (low stop bit) pulses for one cycle and
// rx_data takes the byte, holding it until the next stop bit. The consumer must
// act on the pulse in that cycle; RX has no backpressure. Bridge framing is
// defined in docs/uart_upload.md#bridge-protocol.
module prism_uart_byte #(parameter int DIVIDER = 868) (
    input logic clk,
    input logic n_rst,
    input logic rx,
    output logic tx,
    input logic tx_valid,
    input logic [7:0] tx_data,
    output logic tx_ready,
    output logic rx_valid,
    output logic rx_error,
    output logic [7:0] rx_data
);
    localparam int CW = $clog2(DIVIDER + 1);
    (* ASYNC_REG = "TRUE" *) logic [1:0] rx_sync;
    logic [CW-1:0] tx_count;
    logic [CW-1:0] rx_count;
    logic [9:0] tx_shift;
    logic [7:0] rx_shift;
    logic [3:0] tx_bits; // bits left in the frame, start and stop included; zero is idle
    logic [2:0] rx_bit; // index of the next data bit

    // IDLE detects low; START verifies its center; DATA samples LSB first;
    // STOP emits rx_valid for a high stop bit or rx_error for a low one.
    typedef enum logic [1:0] {IDLE, START, DATA, STOP} rx_state_t;
    rx_state_t rx_state;
    assign tx_ready = tx_bits == 0;
    assign tx = tx_ready ? 1'b1 : tx_shift[0];

    initial if (DIVIDER < 8) begin
        $fatal(1, "UART bridge requires at least eight clocks per bit");
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            rx_sync <= '1;
            tx_count <= 0;
            rx_count <= 0;
            tx_shift <= '1;
            rx_shift <= 0;
            tx_bits <= 0;
            rx_bit <= 0;
            rx_state <= IDLE;
            rx_valid <= 0;
            rx_error <= 0;
            rx_data <= 0;
        end
        else begin
            rx_sync <= {rx_sync[0], rx};

            // Default for the one-cycle RX events; STOP below sets one of them.
            rx_valid <= 0;
            rx_error <= 0;

            // TX remains busy for the full stop bit before accepting a byte.
            if (!tx_ready) begin
                if (tx_count != 0) begin
                    tx_count <= tx_count - 1'b1;
                end
                else begin
                    tx_count <= CW'(DIVIDER - 1);
                    tx_shift <= {1'b1, tx_shift[9:1]};
                    tx_bits <= tx_bits - 1'b1;
                end
            end
            else if (tx_valid) begin
                tx_shift <= {1'b1, tx_data, 1'b0};
                tx_count <= CW'(DIVIDER - 1);
                tx_bits <= 10;
            end

            case (rx_state)
                // Wait half a bit from the falling edge to reach the start bit's center.
                IDLE: begin
                    if (!rx_sync[1]) begin
                        rx_count <= CW'(DIVIDER / 2 - 1);
                        rx_state <= START;
                    end
                end

                // A high line at the start bit's center was a glitch; otherwise
                // the next sample is one bit later, at data bit 0's center.
                START: begin
                    if (rx_count != 0) begin
                        rx_count <= rx_count - 1'b1;
                    end
                    else if (rx_sync[1]) begin
                        rx_state <= IDLE;
                    end
                    else begin
                        rx_count <= CW'(DIVIDER - 1);
                        rx_bit <= 0;
                        rx_state <= DATA;
                    end
                end

                DATA: begin
                    if (rx_count != 0) begin
                        rx_count <= rx_count - 1'b1;
                    end
                    else begin
                        rx_shift[rx_bit] <= rx_sync[1];
                        rx_count <= CW'(DIVIDER - 1);
                        if (rx_bit == 7) begin
                            rx_state <= STOP;
                        end
                        else begin
                            rx_bit <= rx_bit + 1'b1;
                        end
                    end
                end

                STOP: begin
                    if (rx_count != 0) begin
                        rx_count <= rx_count - 1'b1;
                    end
                    else begin
                        rx_state <= IDLE;
                        rx_data <= rx_shift;
                        rx_valid <= rx_sync[1];
                        rx_error <= !rx_sync[1];
                    end
                end
            endcase
        end
    end
endmodule
