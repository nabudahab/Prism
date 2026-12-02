// The program harness drives delayed memory responses and checks completion of the loaded
// assembly program.
// Run: make sim verification/configs/singlecycle.toml BENCH=datapath_tb CASE=assembly_lat7/test_alu_fwd

        verification_env #(.USE_TILE(0)) environment();
