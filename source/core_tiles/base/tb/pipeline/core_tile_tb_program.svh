// The program harness drives delayed memory responses and checks completion of the loaded
// assembly program.
// Run: make sim source/core_tiles/base/core.toml BENCH=core_tile_tb CASE=assembly_lat7/test_alu_fwd

        verification_env #(.EXTENSIONS(EXTENSIONS), .USE_TILE(1)) environment();
