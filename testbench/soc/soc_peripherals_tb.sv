`timescale 1ns/1ps
`include "tile_selection.vh"
`include "mmio_if.vh"
`include "memory_map_pkg.vh"
`include "soc_bench_bindings.vh"

// CASE="integration": blocking MMIO host, production CDC and selected bank;
// eight trials cross serial on/off with four clock ratios and stop the host.
// CASE="gpio_routes": adds pin and IRQ checks for up to two installed GPIO
// banks, using their bound logical pins and interrupt identities.
// CASE="dma_reset": generated bank with DMA and watchdog, production reset
// sequencing and a controlled master target. ASYNC_MASTERS=0 connects clocks;
// ASYNC_MASTERS=1 crosses 100-MHz DMA traffic into a 71.4-MHz target domain.
// DMA_HALF_PS moves the DMA to its own clock of that half-period.
// dma_reset covers reset before and after read/write acceptance, status clearing,
// exclusion from EXEMPT and a successful transfer after every interrupted one.
// Backpressure holds the phase until expiry; odd phases accept an operation
// during the sequencer's request-to-assertion interval.
// Tile witnesses are tied asserted; this bench checks bank and master transport
// reset rather than tile release or memory-fabric coherence.
// CASE="peripheral_irq": a blocking MMIO host drives the bank directly on one 100-MHz
// clock, without the crossing, while it receives GPIO edges and looped-back UART and SPI
// traffic; a second bank with ENABLE_SERIAL=0 checks serial gating. Checks interrupt
// claims, priorities, W1C, masks and device service.
// Case files beside this bench use soc_peripherals_tb_<case>.svh.
// Run: make sim configs/base.toml BENCH=soc_peripherals_tb
module soc_peripherals_tb #(
    parameter bit ASYNC_MASTERS = 1,
    parameter int DMA_HALF_PS = 0, // 0 keeps the DMA on the bank clock
    parameter string CASE = "dma_reset"
);
    if (CASE == "dma_reset") begin : dma_reset
        soc_peripherals_dma_trial #(.ASYNC_MASTERS(ASYNC_MASTERS), .DMA_HALF_PS(DMA_HALF_PS)) fixture();
    end
    if (CASE == "integration" || CASE == "gpio_routes") begin : integration
        wire [1:0] done;
        for (genvar serial_mode = 0; serial_mode < 2; serial_mode++) begin : trials
            soc_peripherals_trial #(.ENABLE_SERIAL(serial_mode == 1),
                .GPIO_ROUTES(CASE == "gpio_routes")) fixture(done[serial_mode]);
        end
        initial begin
            wait (&done);
            $display("PASS soc_peripherals_tb CASE=%s", CASE);
            $finish;
        end
    end
    if (CASE == "peripheral_irq") begin : peripheral_irq
        `include "soc_peripherals_tb_peripheral_irq.svh"
        initial begin
            wait (case_done);
            $display("PASS soc_peripherals_tb CASE=%s", CASE);
            $finish;
        end
    end
    initial begin
        assert (CASE == "dma_reset" || CASE == "integration" || CASE == "gpio_routes" ||
            CASE == "peripheral_irq")
        else begin
            $fatal(1, "Unknown soc_peripherals_tb CASE=%s", CASE);
        end
    end
endmodule

`include "soc_peripherals_tb_integration.svh"

`include "soc_peripherals_tb_dma_reset.svh"
