`timescale 1ns/1ps
`include "riscv_pkg.vh"
`include "memory_bus_pkg.vh"
`include "memory_map_pkg.vh"

`include "mmio_if.vh"

// mmio_device_model alone, driven as an mmio_if host on a 100 MHz clock.
// Stimulus: GPIO byte-lane writes and reads, UART TX and status/RX reads, SPI
// and I2C writes and reads, three rejected accesses, then reset.
// Checks read data per enabled lane, error at completion, completion within 20
// cycles, exactly one side effect per completion, and reset of the outputs.
// The model returns register effects only, so no UART/SPI/I2C wire protocol is
// exercised.
// Run: make sim source/soc/component.toml BENCH=mmio_device_model_tb
module mmio_device_model_tb;
    import riscv_pkg::*;
    import memory_bus_pkg::*;
    import memory_map_pkg::*;
    mmio_if bus();
    logic clk = 0;
    always #5 clk = !clk;
    assign bus.clk = clk;
    logic [31:0] gpio_value;
    int uart_tx_count;
    int uart_rx_count;
    int spi_count;
    int i2c_count;
    logic [7:0] uart_last_tx;
    logic [7:0] spi_result;
    logic [7:0] i2c_result;
    mmio_device_model DUT(bus, gpio_value, uart_tx_count, uart_rx_count,
        spi_count, i2c_count, uart_last_tx, spi_result, i2c_result);
    task automatic access(input word_t address,
        input bit writing,
        input logic [7:0] mask,
        input beat_t payload,
        input beat_t wanted,
        input bit error_expected = 0);
        bit done;
        @(negedge clk);
        bus.valid = 1;
        bus.address = address;
        bus.write = writing;
        bus.byte_enable = mask;
        bus.write_data = payload;
        done = 0;
        for (int cycle = 0; cycle < 20; cycle++) begin
            @(posedge clk);
            if (bus.ready) begin
                assert (bus.error == error_expected)
                    else $fatal(1, "MMIO model error response");
                if (!writing && !error_expected) begin
                    for (int lane = 0; lane < 8; lane++) begin
                        if (mask[lane]) begin
                            assert (bus.read_data[8*lane +: 8] == wanted[8*lane +: 8])
                                else $fatal(1, "MMIO model read at %08x lane %0d", address, lane);
                        end
                    end
                end
                done = 1;
                break;
            end
        end
        assert (done)
            else $fatal(1, "MMIO model timeout");
        @(negedge clk) bus.valid = 0;
        @(negedge clk);
    endtask
    initial begin
        bus.n_rst = 0;
        bus.valid = 0;
        bus.address = 0;
        bus.write = 0;
        bus.byte_enable = 0;
        bus.write_data = 0;
        repeat (2) begin
            @(negedge clk);
        end

        bus.n_rst = 1;
        // Merge individual GPIO bytes, then read the synthetic high-word input unchanged.
        access(GPIO_A_BASE, 1, 8'h0f, 64'h11223344, 0);
        access(GPIO_A_BASE, 1, 8'h02, 64'h0000aa00, 0);
        access(GPIO_A_BASE, 1, 8'h0c, 64'hbbcc0000, 0);
        access(GPIO_A_BASE, 0, 8'h0f, 0, 64'hbbccaa44);
        access(GPIO_A_BASE, 0, 8'hf0, 0, 64'h13579bdf00000000);
        // Transmit A (0x41); repeated RX reads consume Q then R exactly once per completion.
        access(UART_BASE, 1, 8'h01, 64'h41, 0);
        access(UART_BASE, 0, 8'hf0, 0, 64'h0000000100000000);
        access(UART_BASE, 0, 8'h01, 0, 64'h51);
        access(UART_BASE, 0, 8'h01, 0, 64'h52);
        // The register model complements SPI data and XORs I2C data with 0x5a.
        access(SPI_BASE, 1, 8'h01, 64'h3c, 0);
        access(SPI_BASE, 0, 8'h01, 0, 64'hc3);
        access(I2C_BASE, 1, 8'h01, 64'h96, 0);
        access(I2C_BASE, 0, 8'h01, 0, 64'hcc);
        // Reject writes to the synthetic input word, full-beat UART accesses and absent slots.
        // The final counters distinguish a successful access from a duplicated side effect.
        access(GPIO_A_BASE, 1, 8'hf0, 64'hdeadbeef00000000, 0, 1);
        access(UART_BASE, 0, 8'hff, 0, 0, 1); // full-beat UART read
        access(SPI_BASE + 4096, 1, 8'h01, 64'hde, 0, 1); // second SPI slot, which the model omits
        assert (gpio_value == 32'hbbccaa44 && uart_tx_count == 1 && uart_rx_count == 2 &&
            uart_last_tx == 8'h41 && spi_count == 1 && spi_result == 8'hc3 &&
            i2c_count == 1 && i2c_result == 8'hcc)
            else $fatal(1, "MMIO model side effects/counts/byte preservation");
        bus.n_rst = 0;
        @(negedge clk);
        assert (gpio_value == 0 && uart_tx_count == 0 && uart_rx_count == 0 && spi_count == 0 && i2c_count == 0)
            else $fatal(1, "Device reset failed");
        $display("PASS: MMIO register models, changing RX reads, partial writes, waits, errors and reset");
        $finish;
    end
    initial begin
        #100000;
        $fatal(1, "MMIO model test timeout");
    end
endmodule
