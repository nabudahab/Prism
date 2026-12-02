`timescale 1ns/1ps
`include "mmio_if.vh"
`include "memory_map_pkg.vh"

// Independent UART instances use 100 MHz MMIO clocks and asynchronous reset.
// loopback: TX loops to RX. Checks DIVIDER writes below 8 reading back 8,
// single-byte DIVIDER writes merging into the other bytes before that minimum
// applies, byte reception, consuming RX reads, blocking TX, overrun W1C and the
// value of a TX byte that stalled. After that write completes, fields that name
// a DIVIDER write without valid must change nothing.
// error_irq: a pin model sends DIVIDER=8 frames, including low stop bits and a
// three-clock low pulse; checks masked event retention, TX/error IRQ clearing,
// holding-byte preservation, FRAME_ERROR through a following good frame, no byte
// or error from the short pulse and IRQ suppression during reset. Invalid beats
// of each class presented during a TX frame must complete at once with error and
// change no register, RX byte, irq or TX frame.
// Both cases check DMA request levels on every clock edge, and that a TX write
// completes only after the previous frame's stop bit has ended. A coincident RX
// read and stop-bit delivery checks that the replacement byte keeps rx_request high.
// Case files beside this bench use uart_tb_<case>.svh.
// Run: make sim source/soc/peripherals/uart/component.toml BENCH=uart_tb
module uart_tb;
    // Register offsets and IRQ_PENDING/IRQ_ENABLE bits from uart.sv's register table.
    localparam int TX = 'h00;
    localparam int RX = 'h04;
    localparam int STATUS = 'h08;
    localparam int DIVIDER = 'h0c;
    localparam int IRQ_ENABLE = 'h10;
    localparam int IRQ_PENDING = 'h14;
    localparam logic [31:0] RX_VALID = 32'h1;
    localparam logic [31:0] TX_COMPLETE = 32'h2;
    localparam logic [31:0] OVERRUN = 32'h4;
    localparam logic [31:0] FRAME_ERROR = 32'h8;
    // STATUS bit positions differ from IRQ_PENDING: [1] RX_VALID, [2] OVERRUN (W1C).
    localparam int STATUS_RX_VALID = 1;
    localparam logic [31:0] STATUS_OVERRUN = 32'h4;

    wire [1:0] done;

    if (1) begin : loopback
        `include "uart_tb_loopback.svh"
    end

    if (1) begin : error_irq
        `include "uart_tb_error_irq.svh"
    end

    initial begin
        wait (&done);
        $display("PASS: UART loopback, blocking TX, RX consumption, errors, IRQ, DMA requests and reset");
        $finish;
    end
endmodule
