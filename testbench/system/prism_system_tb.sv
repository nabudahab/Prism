`timescale 1ns/1ps

// Generated prism_system with private production SoCs, independently driven clocks,
// RAM observation ports and pin-level UART hosts. Images and clock periods arrive
// through plusargs; prism_system_bindings.svh binds the manifest's public ports.
// COUNT and CLOCK_COUNT match the bound system; HOST_CLOCK indexes the host
// peripheral domain. IMAGE_BYTES bounds each upload buffer by installed RAM.
// CASE=composition checks private ROM/RAM, shared GPIO input, outputs and reset.
// CASE=uart uploads distinct applications through independent boot-service UARTs.
// CASE=bridge checks broadcast upload, selected upload/restart and warm retention.
// CASE=reset holds every domain in reset and checks aggregate halt outputs.
// Case files beside this bench use prism_system_tb_<case>.svh.
// Run: make sim verification/configs/system_uart_bridge.toml BENCH=prism_system_tb
module prism_system_tb #(
    parameter string CASE = "reset",
    parameter int COUNT = 1,
    parameter int CLOCK_COUNT = 1,
    parameter int HOST_CLOCK = 0,
    parameter int IMAGE_BYTES = 65536
);
    if (CASE == "composition") begin : composition
        `include "prism_system_fixture.svh"
        `include "prism_system_tb_composition.svh"
    end
    else if (CASE == "uart") begin : uart
        `include "prism_system_fixture.svh"
        `include "prism_system_tb_uart.svh"
    end
    else if (CASE == "bridge") begin : bridge
        `include "prism_system_fixture.svh"
        `include "prism_system_tb_bridge.svh"
    end
    else if (CASE == "reset") begin : reset
        `include "prism_system_fixture.svh"
        `include "prism_system_tb_reset.svh"
    end
    else begin : invalid_case
        initial begin
            $fatal(1, "Unknown prism_system_tb CASE %s", CASE);
        end
    end
endmodule
