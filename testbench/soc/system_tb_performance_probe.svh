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

`ifdef PRISM_CACHE_OPT
    import "DPI-C" function void prism_cache_start(input int unsigned hart, channel, sets, ways, line_bytes);
    import "DPI-C" function void prism_cache_event(input int unsigned hart, channel,
        input longint unsigned cycle, input int unsigned kind, address, miss, evicted, victim_address);
    import "DPI-C" function string prism_cache_finish();

    `include "cache_probe_slots.svh"

    task automatic publish_cache_stats();
        string path;
        int stream;
        if (!$value$plusargs("CACHE_OPT_JSON=%s", path)) begin
            $fatal(1, "CACHE_OPT needs a report path");
        end
        stream = $fopen(path, "w");
        if (!stream) begin
            $fatal(1, "Cannot open cache report %s", path);
        end
        $fdisplay(stream, "%s", prism_cache_finish());
        $fclose(stream);
    endtask
`endif

    task automatic finish_performance(input bit finish_on_completion);
        if (PERFORMANCE_PROFILE) begin
            profile_finish_on_completion = finish_on_completion;
            profile_finish_requested = 1'b1;
            wait (profile_published);
`ifdef PRISM_CACHE_OPT
            publish_cache_stats();
`endif
        end
    endtask
