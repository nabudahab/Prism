// The program harness runs the loaded assembly program on the tile with delayed
// memory beats and streams its retirement records for the Spike comparison.
// Run: make sim configs/minor.toml BENCH=core_tile_tb CASE=assembly_lat7/test_alu_fwd

        verification_env environment();
