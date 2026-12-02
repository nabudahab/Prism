`ifndef ALU_IF_VH
`define ALU_IF_VH
`include "core_uarch_pkg.vh"
`include "riscv_pkg.vh"

// The caller drives port_a, port_b and op; the combinational ALU drives
// port_out. Unknown operations return zero. Shifts use port_b[4:0];
// comparisons return a zero/one word. There is no clock/reset or completion
// handshake; the caller qualifies result consumption.
interface alu_if;
  import riscv_pkg::*;
  import core_uarch_pkg::*;

  word_t    port_a;
  word_t    port_b;
  word_t    port_out;
  aluop_t   op;
  modport alu (
    input   port_a, port_b, op,
    output  port_out
  );
  modport tb (
    input   port_out,
    output  port_a, port_b, op
  );
endinterface

`endif //ALU_IF_VH
