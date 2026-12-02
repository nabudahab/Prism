`ifndef CSR_FILE_IF_VH
`define CSR_FILE_IF_VH
`include "riscv_pkg.vh"

// The datapath drives address/operation/operand for a combinational read
// and legality check; the CSR file returns read_data, exists, write_illegal,
// architectural state and pending (locally enabled interrupt levels).
// operation is funct3; operand_nonzero reflects rs1/zimm != 0 for CSRRS/RC.
// On posedge clk, commit applies a legal CSR operation and retired increments
// minstret when enabled. The caller suppresses both on a trap and asserts
// mret only for a retiring MRET. trap_enter captures trap_pc/cause/value and
// overrides MRET/software writes to overlapping trap state on that edge.
// read_data is valid only for an existing CSR; write_illegal includes absent
// addresses and writes to read-only CSRs. No request is buffered or stalled.
// The owning CSR file uses asynchronous active-low n_rst; IRQ inputs must
// already be clk-domain levels.
interface csr_file_if;
    import riscv_pkg::*;
    logic [11:0] address;
    word_t operand;
    word_t read_data;
    logic [2:0] operation;
    logic operand_nonzero;
    logic exists;
    logic write_illegal;
    logic commit;
    logic retired;
    logic mret;
    logic trap_enter;
    word_t trap_pc;
    word_t trap_cause;
    word_t trap_value;
    word_t mepc;
    word_t mtvec;
    word_t mstatus;
    word_t mie;
    word_t pending;
    modport rf(input address, operand, operation, operand_nonzero, commit,
        retired, mret, trap_enter, trap_pc, trap_cause, trap_value,
        output read_data, exists, write_illegal, mepc, mtvec, mstatus, mie, pending
    );
endinterface
`endif
