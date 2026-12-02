`ifndef FORWARD_IF_VH
`define FORWARD_IF_VH
`include "datapath_packets_pkg.vh"

// The datapath drives registers and integer producer records; forwarding
// returns grant_A/B combinationally. Base matches in decode: mem_source describes current EX,
// wb_source current MEM, because registered grants select their values after
// the consumer enters EX. Each grant is one-hot: an available nonzero MEM
// match, else an available nonzero WB match, else the saved operand. Producer
// value fields are not read here. The caller interlocks late results (loads,
// multiplies, divides) and saves resolved operands while EX is held.
// Purely combinational, with no clock or reset; consumers qualify every effect.
interface forward_if;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;

    register_indices_t registers;
    bypass_source_t mem_source;
    bypass_source_t wb_source;
    forward_grants_t grant_A;
    forward_grants_t grant_B;

    modport f (
        input registers, mem_source, wb_source,
        output grant_A, grant_B
    );
    modport tb (
        input grant_A, grant_B,
        output registers, mem_source, wb_source
    );
endinterface
`endif
