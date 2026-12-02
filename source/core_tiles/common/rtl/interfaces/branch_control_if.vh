`ifndef BRANCH_CONTROL_IF_VH
`define BRANCH_CONTROL_IF_VH
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "datapath_packets_pkg.vh"

// The datapath drives control, prepared prediction checks and resolved
// register operands rdat1/rdat2; the resolver drives taken, pcSRC and
// prediction_wrong combinationally. There is no clocked state or handshake.
// control.kind selects equality, signed less-than or unsigned less-than;
// CMP_NONE uses control.unconditional. taken is that raw result XOR invert.
// expected_result = predicted_action[0] XOR invert, prepared by decode.
// static_error = predicted_action[1] OR (predicted_action[0] && target_mismatch),
// also prepared by decode, comparing its PC-relative target to the prediction.
// prediction_wrong ORs static_error with raw-result XOR expected_result.
// pcSRC is BRANCH when taken and CONTINUE when clear.
// The caller qualifies redirects/training with valid advancing instructions,
// computes targets and handles JALR's EX target separately.
interface branch_control_if;
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    import datapath_packets_pkg::*;
    branch_control_t control;
    logic expected_result;
    logic static_error;
    logic prediction_wrong;
    word_t rdat1;
    word_t rdat2;
    logic taken;
    pcSRC_t pcSRC;

    modport bc (
        input control, expected_result, static_error, rdat1, rdat2,
        output taken, pcSRC, prediction_wrong
    );

    modport tb (
        output control, expected_result, static_error, rdat1, rdat2,
        input taken, pcSRC, prediction_wrong
    );
endinterface

`endif // BRANCH_CONTROL_IF_VH
