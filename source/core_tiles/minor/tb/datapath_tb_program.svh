// The program harness runs the loaded assembly program on the datapath with
// every lookup and access answered after +LATENCY cycles.
// Run: make sim source/core_tiles/minor/core.toml BENCH=datapath_tb CASE=assembly_lat7/test_alu_fwd

        verification_env #(.USE_TILE(0)) environment();
