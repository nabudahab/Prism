// Adapter fixtures terminate AHB phases through the uncached transports.
// A tile build reads its generated tile_selection.vh, which comes first on the
// include path.
`define PRISM_ICACHE_MODULE uncached_instruction
`define PRISM_DCACHE_MODULE uncached_data
