`ifndef SOC_CONFIG_PKG_VH
`define SOC_CONFIG_PKG_VH
`include "memory_layout.vh"

// Installed storage capacities; address reservations live in memory_map_pkg.
package soc_config_pkg;
    localparam logic [31:0] RAM_BYTES = `PRISM_RAM_BYTES;
    localparam int RAM_DEBUG_ADDR_W = $clog2(RAM_BYTES / 4);
    localparam int BOOT_ROM_BYTES = `PRISM_BOOT_ROM_BYTES;
endpackage
`endif // SOC_CONFIG_PKG_VH
