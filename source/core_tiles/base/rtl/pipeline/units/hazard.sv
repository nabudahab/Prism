`ifndef HAZARD
`define HAZARD
`include "hazard_if.vh"

// Combinational late-result interlock (hazard_if.vh). Hold IF/ID and insert an
// ID/EX bubble when decode consumes the nonzero destination of a load,
// multiply or divide in EX; these results complete in MEM and forward from WB.
module hazard (hazard_if.h hif);
    // Decode source indices are already masked by operand use. A MEM miss
    // already holds EX/ID. A completed MEM arithmetic/load result reaches WB
    // as its consumer reaches EX, so it does not require another bubble.
    assign hif.interlock = hif.execute_request.pending &&
        hif.execute_request.destination != '0 &&
        (hif.execute_request.destination == hif.decode_request.rs1 ||
        hif.execute_request.destination == hif.decode_request.rs2);
endmodule
`endif
