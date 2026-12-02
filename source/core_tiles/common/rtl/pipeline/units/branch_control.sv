`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "branch_control_if.vh"

// Combinational resolution under branch_control_if.vh.
module branch_control(
    branch_control_if.bc cif
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    logic equal;
    logic unsigned_lt;
    logic signed_lt;
    assign equal = cif.rdat1 == cif.rdat2;
    assign unsigned_lt = cif.rdat1 < cif.rdat2;
    assign signed_lt = cif.rdat1[31] != cif.rdat2[31] ? cif.rdat1[31] : unsigned_lt;

    import datapath_packets_pkg::*;
    logic comparison_result;
    always_comb begin : resolve_comparison
        case (cif.control.kind)
            CMP_EQ: begin
                comparison_result = equal;
            end

            CMP_SLT: begin
                comparison_result = signed_lt;
            end

            CMP_ULT: begin
                comparison_result = unsigned_lt;
            end

            default: begin
                comparison_result = cif.control.unconditional;
            end
        endcase
    end
    // Decode folds branch polarity and the prediction into expected_result, so
    // the misprediction check uses the raw comparison; taken applies invert and
    // gives the resolved direction for redirect and predictor training.
    assign cif.taken = comparison_result ^ cif.control.invert;
    assign cif.prediction_wrong = cif.static_error ||
                                  (comparison_result ^ cif.expected_result);
    assign cif.pcSRC = cif.taken ? BRANCH : CONTINUE;
endmodule
