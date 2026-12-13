// PRISM_PROFILE_DUT names the SoC instance in the selected bench case.
    bit profile_finish_requested;
    bit profile_finish_on_completion;
    wire [NUM_HARTS-1:0] profile_published;
    wire [NUM_HARTS-1:0] profile_window;
`include "profile_slots.svh"
`ifndef PRISM_SLOT0_PROBE_PERFORMANCE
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
            wait (&profile_published);
        end
    endtask
