`timescale 1ns/1ps

`include "memory_map_pkg.vh"          // RAM_BASE, the reset entry of RAM-linked programs
`include "soc_config_pkg.vh"          // Installed RAM size

// SoC program fixture for synthesis_top RTL and netlists. It writes +IMAGE
// through the RAM debug port in reset, then runs from RAM_BASE with serial
// inputs and interrupts idle. It traces wrapper outputs and reads +DUMP
// through the same port.
// Run: make gls configs/base.toml BOUNDARY=soc NETLIST=routed PLATFORM=nexys_video
module synthesis_top_tb;
    localparam int WORDS = soc_config_pkg::RAM_BYTES / 4;
    localparam int ADDR_W = soc_config_pkg::RAM_DEBUG_ADDR_W;

    logic clk;
    logic peripheral_clk;
    logic n_rst;
    real input_delay_ns;
    logic window_done;
    logic load_ready;
    bit load_done;
    string image_path;
    string dump_path;

    logic [ADDR_W-1:0] dbg_scan = '0;
    logic [ADDR_W-1:0] dbg_addr;
    logic [31:0] load_word = '0;
    logic [31:0] dbg_data_in;
    logic load_write = 1'b0;
    logic dbg_write;
    logic [31:0] dbg_data_out;
    logic halted;
    logic uart_tx;
    logic spi_mosi;
    logic spi_sck;
    logic spi_cs_n;
    logic [3:0] peripheral_outputs = 4'hf;
    logic [31:0] image [0:WORDS-1];

`ifdef PRISM_GATE_LEVEL_RTL
    synthesis_top #(
        .RESET_PC(memory_map_pkg::RAM_BASE)
    ) dut (
`else
    synthesis_top dut (
`endif
        .clk(clk),
        .n_rst(n_rst),
        .peripheral_clk(peripheral_clk),
        .peripheral_n_rst(n_rst), // the peripheral domain resets with the CPU
        .dbg_addr(dbg_addr),
        .dbg_write(dbg_write),
        .dbg_data_in(dbg_data_in),
        .dbg_data_out(dbg_data_out),
        .halted(halted),
`define PRISM_CONNECT_uart_tx uart_tx
`define PRISM_CONNECT_spi_mosi spi_mosi
`define PRISM_CONNECT_spi_sck spi_sck
`define PRISM_CONNECT_spi_cs_n spi_cs_n
`include "soc_default_connections.vh"
`undef PRISM_CONNECT_uart_tx
`undef PRISM_CONNECT_spi_mosi
`undef PRISM_CONNECT_spi_sck
`undef PRISM_CONNECT_spi_cs_n
        .soft_irq(1'b0),
        .timer_irq(1'b0),
        .external_irq(1'b0)
    );

    gate_level_delay #(.WIDTH(ADDR_W + 1 + 32)) debug_input (
        .delay_ns(input_delay_ns),
        .d({dbg_scan, load_write, load_word}),
        .q({dbg_addr, dbg_write, dbg_data_in})
    );

    gate_level_harness #(.WIDTH(37), .LOAD_IMAGE(1)) harness (
        .clk(clk),
        .peripheral_clk(peripheral_clk),
        .n_rst(n_rst),
        .input_delay_ns(input_delay_ns),
        .observed({halted, dbg_data_out, peripheral_outputs}),
        .halted(halted),
        .load_done(load_done),
        .load_ready(load_ready),
        .window_done(window_done)
    );

    initial begin
        if (!$value$plusargs("IMAGE=%s", image_path)) begin
            $fatal(1, "Supply +IMAGE");
        end
        $readmemh(image_path, image);
        wait (load_ready);
        // Drive each word after a rising edge and hold it through the next.
        for (int i = 0; i < WORDS; i++) begin
            @(posedge clk);
            dbg_scan <= ADDR_W'(i);
            load_word <= image[i];
            load_write <= 1'b1;
        end
        @(posedge clk);
        load_write <= 1'b0;
        dbg_scan <= '0;
        load_done = 1'b1;
    end

    // UART/SPI outputs belong to the peripheral clock domain; capture them on
    // its rising edge before they enter the trace.
    always @(posedge peripheral_clk) begin
        peripheral_outputs <= {uart_tx, spi_mosi, spi_sck, spi_cs_n};
    end

    // Walk dbg_addr through every RAM word, one per cycle, so the trace
    // records RAM contents alongside halted and the UART/SPI outputs.
    always @(posedge clk) begin
        if (n_rst && !window_done) begin
            dbg_scan <= (dbg_scan == ADDR_W'(WORDS - 1)) ? '0 : dbg_scan + 1'b1;
        end
    end

    // After the window, read every RAM word through the debug port into +DUMP
    // while the program waits in WFI. A read returns on the second rising
    // edge after its address changes.
    always @(posedge window_done) begin
        repeat (4) begin
            @(posedge clk);
        end
        for (int i = 0; i < WORDS + 2; i++) begin
            @(posedge clk);
            if (i >= 2) begin
                image[i - 2] = dbg_data_out;
            end
            if (i < WORDS) begin
                dbg_scan <= ADDR_W'(i);
            end
        end
        if ($value$plusargs("DUMP=%s", dump_path)) begin
            $writememh(dump_path, image);
        end
        $finish;
    end
endmodule
