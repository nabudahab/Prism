`ifndef CONTROL_IF_VH
`define CONTROL_IF_VH
`include "core_uarch_pkg.vh"
`include "datapath_packets_pkg.vh"
`include "riscv_pkg.vh"

// The datapath drives instruction; the combinational decoder returns control
// and exception_valid/cause/mtval. No clock/reset or completion handshake is
// present. Exception payload is meaningful only with exception_valid; a decode
// exception clears ordinary controls. The caller supplies the instruction PC,
// qualifies occupancy, and suppresses all effects of invalid/faulting packets.
// The Base decoder raises an illegal-instruction exception for an
// unimplemented CSR address or a write to a read-only CSR (csr_implemented in
// core_uarch_pkg.vh); a core with other CSRs supplies its own legality check.
interface control_if;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;
    instruction_t instruction;

    decode_control_t control;
    logic exception_valid;
    logic [7:0] exception_cause;
    word_t exception_mtval;
    modport c (
        input   instruction,
        output  control, exception_valid, exception_cause, exception_mtval
    );
    modport tb (
        output  instruction,
        input   control, exception_valid, exception_cause, exception_mtval
    );
endinterface

`endif //CONTROL_IF_VH
