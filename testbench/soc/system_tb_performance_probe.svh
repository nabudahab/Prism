// PRISM_PROFILE_DUT names the SoC instance in the selected bench case.
    bit profile_finish_requested;
    bit profile_finish_on_completion;
    wire profile_published;
`ifdef PRISM_SLOT0_PROBE_PERFORMANCE
    if (PERFORMANCE_PROFILE) begin : performance
`ifdef PRISM_TILE_ARRAY
`define PRISM_PROFILE_TILE `PRISM_PROFILE_DUT.CPU.cluster.tile_0.implementation
`else
`define PRISM_PROFILE_TILE `PRISM_PROFILE_DUT.CPU.harts[0].tile
`endif
`define PRISM_PROFILE_BUS `PRISM_PROFILE_DUT.CPU.tile_bus[0]
`include "core_performance_probe.svh"
`undef PRISM_PROFILE_BUS
`undef PRISM_PROFILE_TILE
    end
`else
    if (PERFORMANCE_PROFILE) begin : no_performance_probe
        initial begin
            $fatal(1, "Hart 0 has no performance profile probe");
        end
    end
`endif

    task automatic finish_performance(input bit finish_on_completion);
        if (PERFORMANCE_PROFILE) begin
            profile_finish_on_completion = finish_on_completion;
            profile_finish_requested = 1'b1;
            wait (profile_published);
        end
    endtask
