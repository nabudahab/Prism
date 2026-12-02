`ifndef ALU_IF_VH
`define ALU_IF_VH

`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"

// The datapath/tb drives port_a, port_b and op; the ALU drives port_out,
// zero, neg and overflow combinationally. zero tests the selected result and
// neg is its sign bit; overflow is signed ADD/SUB overflow (zero otherwise).
// There is no clock, reset, request storage or completion handshake.
interface alu_if;

    import riscv_pkg::*;
    import core_uarch_pkg::*;
    logic neg;
    logic overflow;
    logic zero;
    word_t port_a;
    word_t port_b;
    word_t port_out;
    aluop_t   op;

    modport alu (
        input   port_a, port_b, op,
        output  neg, overflow, zero, port_out
    );

    modport tb (
        input   neg, overflow, zero, port_out,
        output  port_a, port_b, op
    );
endinterface
`endif //ALU_IF_VH
