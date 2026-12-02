`ifndef CONTROL_IF_VH
`define CONTROL_IF_VH
`include "riscv_pkg.vh"
`include "control_types_pkg.vh"

// The datapath drives instruction and the decoder returns control
// combinationally; there is no clock or stored instruction. Branch decisions
// come from branch_control, so decode never depends on the ALU.
interface control_if;
    import riscv_pkg::*;
    import control_types_pkg::*;
    word_t instruction;
    decode_control_t control;
    modport c(input instruction, output control);
endinterface
`endif
