`include "riscv_pkg.vh"
`include "memory_bus_pkg.vh"
`include "memory_map_pkg.vh"

`include "mmio_if.vh"

// Simulation-only register model of one GPIO, UART, SPI and I2C slot at each
// family's base address, on bus.clk with asynchronous active-low bus.n_rst.
// ready is low in the cycle that captures a beat, then stays low for 0, 1 or
// 7 more cycles, rotating per completion without error. Each effect applies
// once, at a completion without error. Serial results are synthetic register values, not
// wire protocols. The outputs expose the effects for checking.
// Checked by mmio_device_model_tb.sv; system_tb.sv instantiates it.
module mmio_device_model (
    mmio_if.device bus,
    output logic [31:0] gpio_value, // GPIO low word, merged per byte lane
    output int uart_tx_count, // successful TX writes
    output int uart_rx_count, // successful byte-0 RX reads
    output int spi_count,
    output int i2c_count,
    output logic [7:0] uart_last_tx,
    output logic [7:0] spi_result, // last SPI write XOR 0xff
    output logic [7:0] i2c_result // last I2C write XOR 0x5a
);
    import riscv_pkg::*;
    import memory_bus_pkg::*;
    import memory_map_pkg::*;
    logic pending = 0;
    logic saved_write;
    word_t saved_address;
    beat_t saved_data;
    logic [7:0] saved_mask;
    int age = 0;
    int delay_cycles = 0;
    int transactions = 0;
    logic legal;
    logic low_word;
    logic high_word;
    assign low_word = bus.byte_enable != 0 && (bus.byte_enable & 8'hf0) == 0;
    assign high_word = bus.byte_enable == 8'hf0;
    // The host must hold a captured request stable until completion; the saved_*
    // copies check that. Only completions without error advance the delay pattern.
    assign bus.ready = bus.n_rst && pending && age >= delay_cycles;
    assign bus.error = !legal;

    always_comb begin
        legal = 0;
        bus.read_data = 0;
        case (bus.address)
            // Synthetic layout: GPIO output in the low word, fixed input 0x13579bdf in the high.
            // UART reads return Q (0x51), R (0x52), ...; SPI/I2C return XOR-generated results.
            GPIO_A_BASE: begin
                legal = low_word || (high_word && !bus.write);
                bus.read_data = {32'h1357_9bdf, gpio_value};
            end

            UART_BASE: begin
                legal = bus.byte_enable == 8'h01 || (high_word && !bus.write);
                bus.read_data = {32'h0000_0001, 24'b0, 8'(32'h51 + uart_rx_count)};
            end

            SPI_BASE: begin
                legal = bus.byte_enable == 8'h01 || (high_word && !bus.write);
                bus.read_data = {32'h0000_0001, 24'b0, spi_result};
            end

            I2C_BASE: begin
                legal = bus.byte_enable == 8'h01 || (high_word && !bus.write);
                bus.read_data = {32'h0000_0001, 24'b0, i2c_result};
            end

            default: begin
            end
        endcase
    end

    always @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            pending <= 0;
            age <= 0;
            delay_cycles <= 0;
            transactions <= 0;
            gpio_value <= 0;
            uart_tx_count <= 0;
            uart_rx_count <= 0;
            spi_count <= 0;
            i2c_count <= 0;
            uart_last_tx <= 0;
            spi_result <= 0;
            i2c_result <= 0;
        end
        else begin
            if (pending) begin
                assert (bus.valid && bus.write == saved_write && bus.address == saved_address &&
                    bus.byte_enable == saved_mask && (!saved_write || bus.write_data == saved_data))
                    else $fatal(1, "MMIO request changed during a wait state");
                if (bus.ready) begin
                    pending <= 0;
                    age <= 0;
                    // Apply each side effect only on the ready edge, so a held valid never replays it.
                    if (!bus.error) begin
                        transactions <= transactions + 1;
                        if (bus.write) begin
                            case (bus.address)
                                GPIO_A_BASE: begin
                                    for (int lane = 0; lane < 4; lane++) begin
                                        if (bus.byte_enable[lane]) begin
                                            gpio_value[8*lane +: 8] <= bus.write_data[8*lane +: 8];
                                        end
                                    end
                                end

                                UART_BASE: begin
                                    uart_last_tx <= bus.write_data[7:0];
                                    uart_tx_count <= uart_tx_count + 1;
                                end

                                SPI_BASE: begin
                                    spi_result <= bus.write_data[7:0] ^ 8'hff;
                                    spi_count <= spi_count + 1;
                                end

                                I2C_BASE: begin
                                    i2c_result <= bus.write_data[7:0] ^ 8'h5a;
                                    i2c_count <= i2c_count + 1;
                                end

                                default: begin
                                end
                            endcase
                        end
                        else begin
                            if (bus.address == UART_BASE && bus.byte_enable == 8'h01) begin
                                uart_rx_count <= uart_rx_count + 1;
                            end
                        end
                    end
                end
                else begin
                    age <= age + 1;
                end
            end
            else begin
                if (bus.valid) begin
                    assert (bus.address[2:0] == 0)
                        else $fatal(1, "Unaligned MMIO beat");
                    pending <= 1;
                    age <= 0;
                    // Exercise both immediate and delayed responses after capture.
                    case (transactions % 3)
                        0: begin
                            delay_cycles <= 0;
                        end

                        1: begin
                            delay_cycles <= 1;
                        end

                        2: begin
                            delay_cycles <= 7;
                        end
                    endcase
                    saved_write <= bus.write;
                    saved_address <= bus.address;
                    saved_data <= bus.write_data;
                    saved_mask <= bus.byte_enable;
                end
            end
        end
    end
endmodule
