`include "memory_map_pkg.vh"
`include "soc_config_pkg.vh"
`include "mmio_if.vh"
`include "memory_port_if.vh"

// Flat-port, synthesis-only wrapper around the build-selected system.
// make lint, make synth <SoC manifest> and gate-level simulation use it; it
// has no board pads or vendor IP. clk/n_rst clock the CPU, RAM and ROM.
// peripheral_clk/peripheral_n_rst clock the peripheral bank behind the MMIO
// clock-domain crossing (ASYNC_PERIPHERALS=1); assert both resets together and
// release each on its own clock. The external MMIO port is disabled and tied to
// an error response.
// RESET_PC selects the entry and defaults to the boot ROM. On-chip RAM takes
// MEM_INIT_FILE or debug writes during reset. External RAM exposes its controller port.
module synthesis_top #(
    parameter string MEM_INIT_FILE = "",
    parameter logic [31:0] RESET_PC = memory_map_pkg::BOOT_ROM_BASE
) (
    input logic clk, n_rst,
    input logic peripheral_clk, peripheral_n_rst,
    input logic [soc_config_pkg::RAM_DEBUG_ADDR_W-1:0] dbg_addr,
    input logic dbg_write,
    input logic [31:0] dbg_data_in,
    output logic [31:0] dbg_data_out,
    output logic halted,
`include "memory_ports.vh"
`include "soc_ports.vh"
    input tri0 soft_irq, timer_irq, external_irq
);
    memory_port_if test_port();
    mmio_if mmio();
    assign mmio.ready = 0;
    assign mmio.error = 1;
    assign mmio.read_data = 0;
    assign test_port.valid = 1'b0;
    assign test_port.operation = memory_bus_pkg::MEMORY_READ;
    assign test_port.address = '0;
    assign test_port.write_data = '0;
    assign test_port.byte_enable = '0;

    system #(.MEM_INIT_FILE(MEM_INIT_FILE), .RESET_PC(RESET_PC), .ASYNC_PERIPHERALS(1)) soc (
        .clk(clk), .n_rst(n_rst),
        .tile_clk({`PRISM_NUM_HARTS{clk}}), .tile_n_rst({`PRISM_NUM_HARTS{n_rst}}),
        .private_clk({`PRISM_PERIPHERAL_PORTS{peripheral_clk}}), .private_n_rst({`PRISM_PERIPHERAL_PORTS{peripheral_n_rst}}),
        .board_n_rst(n_rst), .peripheral_clk(peripheral_clk), .peripheral_n_rst(peripheral_n_rst), .soft_irq(soft_irq), .timer_irq(timer_irq), .external_irq(external_irq), .RESTART_APPLICATION(1'b0), .test_port(test_port), .halted(halted),
`include "memory_connections.vh"
`include "soc_connections.vh"
        .dbg_addr(dbg_addr), .dbg_write(dbg_write), .dbg_data_in(dbg_data_in),
        .dbg_data_out(dbg_data_out), .mmio(mmio)
    );
endmodule
