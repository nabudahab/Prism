`ifndef BRANCH_PRED_IF_VH
`define BRANCH_PRED_IF_VH
`include "core_uarch_pkg.vh"
`include "datapath_packets_pkg.vh"
`include "riscv_pkg.vh"

// The datapath supplies the fetch PC and instruction. The predictor responds
// combinationally on every lookup. The caller decides when to consume the word.
// Assert feedback.enable only on the rising clk edge when a BTYPE or JAL
// instruction leaves EX. Each enabled table accepts one result per edge.
// Lookups see the update after the following edge. A predictor with both
// tables disabled ignores feedback.
// CONTINUE selects fall-through. Only BTYPE and JAL can select BRANCH.
// JALR always redirects in EX. With C, use the instruction's halfword PC
// and place its first parcel in bits [15:0]. Report a compressed branch or
// jump using the opcode of its expansion. Asynchronous active-low n_rst
// discards buffered feedback and makes every table entry cold.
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
