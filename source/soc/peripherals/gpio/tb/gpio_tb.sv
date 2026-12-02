`include "mmio_if.vh"
// Independent gpio instances at the default GPIO_A base, each on its own
// 100 MHz bus clock with asynchronous reset.
// registers: gpio_in held at 0x96. The access task checks ready, error and
// read data within the request cycle. Checks the synchronized INPUT read,
// OUTPUT and OUTPUT_ENABLE writes in the upper and lower beat halves,
// SET/CLEAR/TOGGLE writes, that SET/CLEAR/TOGGLE read OUTPUT rather than
// OUTPUT_ENABLE, that only byte 0 updates a register, error responses that
// leave state unchanged, and asynchronous reset.
// edge_irq: one trial per SYNCHRONIZE_INPUT value drives input edges. Checks
// rising, falling and both-edge selection, pending edges retained while masked,
// the irq level under IRQ_ENABLE, W1C clearing, a new edge winning over a W1C
// of the same bit on the same clock edge, reset of the interrupt registers,
// no edge when a selection arms on a settled level, edges on an output-enabled
// pin, input sampling and capture under a legal access on every clock, and
// selected edges on all eight pins in one clock all becoming pending.
// Case files beside this bench use gpio_tb_<case>.svh.
// Run: make sim source/soc/peripherals/gpio/component.toml BENCH=gpio_tb
module gpio_tb;
    wire [2:0] done; // registers, then edge_irq's SYNCHRONIZE_INPUT 0 and 1 trials

    if (1) begin : registers
        `include "gpio_tb_registers.svh"
    end

    if (1) begin : edge_irq
        `include "gpio_tb_edge_irq.svh"
    end

    initial begin
        wait (&done);
        $display("PASS: GPIO lanes, registers, input synchronization, edge interrupts, errors and reset");
        $finish;
    end
endmodule
