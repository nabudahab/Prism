`ifndef BRANCH_PRED_IF_VH
`define BRANCH_PRED_IF_VH
`include "core_uarch_pkg.vh"
`include "datapath_packets_pkg.vh"
`include "riscv_pkg.vh"

// The datapath drives fetch (current PC/instruction) and feedback (resolved branch);
// the predictor returns a combinational prediction from registered table state.
// Lookup has no valid or handshake; the caller decides separately whether the
// fetched word is consumed. Each rising clk edge with feedback.enable captures
// one BTYPE/JAL result; lookups observe its training after the following edge.
// Enable it only on the edge the resolved branch leaves EX, and never for held
// or discarded work.
// Before an index is trained, BTYPE predicts taken iff instruction bit 31 is
// set and JAL predicts taken. Their targets are fetch.pc plus the signed B/J
// immediate. Trained indices use the saved direction and target, including
// aliases at other PCs. JALR predicts CONTINUE and is redirected by EX.
// With C, fetch.pc is the instruction's own 2-byte-aligned PC and a 16-bit
// instruction occupies bits [15:0]; c.beqz/c.bnez follow the BTYPE rules,
// using the offset's sign bit, and c.j/c.jal follow the JAL rules. Feedback
// reports a 16-bit jump or branch with its expansion's opcode.
// Asynchronous active-low n_rst clears tracking, counters and targets.
interface branch_pred_if;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;

    branch_fetch_t fetch;
    branch_feedback_t feedback;
    // Target is meaningful only when action is BRANCH.
    branch_prediction_t prediction;

    modport bp (
        input fetch, feedback,
        output prediction
    );

    modport tb (
        output fetch, feedback,
        input prediction
    );

endinterface

`endif // BRANCH_PRED_IF_VH
