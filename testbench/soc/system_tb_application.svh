// ROM application environment for application, uart_loader and boot_hart cases.
// Generated app_soc_instance.vh binds only the selected SoC's ports and loopbacks.
// Run: make sim configs/base.toml BENCH=system_tb CASE=application_interrupts
`ifdef PRISM_SYSTEM_APP
    localparam int BIT_CLOCKS = (PERIPHERAL_HZ + BAUD / 2) / BAUD; // peripheral edges per rounded UART bit
    localparam int BIT_DIV = (CLOCK_HZ + BAUD / 2) / BAUD; // CPU edges per rounded UART bit
    logic clk = 0;
    logic peripheral_clk = 0;
    logic n_rst = 0;
    logic uart_rx = 1;
    wire uart_tx;
    wire [7:0] application_gpio_out;
    wire [APP_OUTPUT_BITS-1:0] application_outputs;
    logic restart_application = 0;
    memory_port_if debug_bus();
    logic halted;
    mmio_if external_bus();

    // Half periods in ns: 500000000.0 / f = 1e9 / (2 f).
    always #(500000000.0 / CLOCK_HZ) begin
        clk = !clk;
    end
    always #(500000000.0 / PERIPHERAL_HZ) begin
        peripheral_clk = !peripheral_clk;
    end
    assign external_bus.ready = 1;
    assign external_bus.error = 1;
    assign external_bus.read_data = 0;
`ifdef PRISM_EXTERNAL_MEMORY
    `include "system_tb_external_storage.svh"
`endif
`include "app_soc_instance.vh"
    wire application_outputs_match =
        (APP_GPIO_EXPECT < 0 || application_gpio_out == 8'(APP_GPIO_EXPECT)) &&
        (application_outputs & APP_OUTPUT_MASK) === APP_OUTPUT_VALUE;

    if (CASE == "application") begin : application
        localparam bit PROFILE_APPLICATION = 1;
`define PRISM_PROFILE_DUT system_tb.app.dut
`include "system_tb_performance_probe.svh"
`undef PRISM_PROFILE_DUT
        `include "system_tb_app_run.svh"
    end
    else if (CASE == "uart_loader") begin : uart_loader
        `include "system_tb_uart_loader.svh"
    end
    else if (CASE == "boot_hart") begin : boot_hart
        `include "system_tb_boot_hart.svh"
    end
`else
    initial begin
        $fatal(1, "Application cases require generated SoC port bindings");
    end
`endif
