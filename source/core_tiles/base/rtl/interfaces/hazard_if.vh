`ifndef HAZARD_IF_VH
`define HAZARD_IF_VH
`include "datapath_packets_pkg.vh"

// The datapath drives decode_request with unused source indices zeroed and
// execute_request with the current EX instruction's destination; pending marks
// a result that completes in MEM (a load, multiply or divide). The
// hazard unit returns combinational interlock on a nonzero register match: the
// datapath retains IF/ID and loads a bubble into ID/EX. Stage-register enables and
// other stalls/redirects belong to the datapath. Purely combinational; the
// caller zeroes the indices of invalid packets (decode_hazard and load_hazard
// in datapath_packets_pkg.vh).
interface hazard_if;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;

    decode_hazard_t decode_request;
    load_hazard_t execute_request;
    logic interlock; // Decode waits one cycle for EX's late result.

    modport h (input decode_request, execute_request,
               output interlock);
    modport tb (input interlock,
                output decode_request, execute_request);
endinterface
`endif
