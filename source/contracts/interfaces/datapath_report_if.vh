`ifndef DATAPATH_REPORT_IF_VH
`define DATAPATH_REPORT_IF_VH
`include "datapath_report_pkg.vh"

// Retirement report from one hart to passive observers such as the Spike
// comparison harness. The producer drives retired; consumers only observe it,
// with no backpressure.
//   Lanes: LANES is a positive publication capacity chosen at instantiation.
//     Scalar producers use lane zero and clear every unused lane. Consumers
//     obtain the lane count from the connected retired array.
//   Timing: retired is synchronous to the producing hart's clock, which is
//     the tile's own clock when its SoC gives tiles separate clock domains.
//     Program harnesses sample once per cycle of that clock after its
//     falling-edge nonblocking updates. Hold each record stable through that
//     sample. Base publishes on the rising-edge WB commit or
//     trap entry, and SERV on the rising edge that ends the instruction. Singlecycle captures on the rising edge and publishes on
//     the next falling edge.
//   Each report cycle is new: set valid only for cycles with new records and
//     never repeat a held instruction. Consumers take valid lanes once, in
//     ascending lane order.
//   Order: publish instruction retirements and trap entries in architectural
//     order, contiguous across valid lanes and cycles. Reset clears valid and
//     restarts order at zero.
//   A producer may tie retired to '0 (the Hazard3 tile does); an empty report
//     carries no information about execution progress.
// The record schema and field normalization are in datapath_report_pkg.vh.
interface datapath_report_if #(parameter int LANES = 1);
    import datapath_report_pkg::*;
    retirement_t [LANES-1:0] retired;
    if (LANES < 1) begin : invalid_lane_count
        initial $fatal(1, "datapath_report_if requires LANES >= 1");
    end

    modport producer(output retired);
    modport consumer(input retired);
endinterface
`endif
