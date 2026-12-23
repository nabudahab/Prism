`ifndef CORE_UARCH_PKG_VH
`define CORE_UARCH_PKG_VH
`include "core_config.vh"

// Parameters passed to the pinned SERV CPU and the derived software ISA.
package core_uarch_pkg;
    // Operand bits processed per clock: 1 (SERV) or 4 (QERV).
    parameter int DATAPATH_BITS = `PRISM_CORE_DATAPATH_BITS;
    localparam logic [25:0] ISA_EXTENSIONS = 26'd1 << 8; // MISA.I
    localparam string ISA_MARCH = "rv32i_zicsr_zifencei";
    localparam string ISA_CUSTOM_EXTENSIONS = "";
endpackage
`endif
