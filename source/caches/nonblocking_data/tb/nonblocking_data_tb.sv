`timescale 1ns/1ps
`include "tile_selection.vh"
`include "memory_map_pkg.vh"
`include "dcache_uarch_pkg.vh"
`include "cache_fabric_if.vh"
`include "dcache_if.vh"
`include "coherent_bus_if.vh"
`include "memory_port_if.vh"
`include "mmio_if.vh"
`include "atomic_snoop_uarch_pkg.vh"

// Two nonblocking_data adapters share a coherent fabric and a masked master.
// Trial 0 uses clean data from memory, trial 1 from the peer. Both check
// posted stores, ownership, locks, snoops, dirty victims and refill faults.
// The defer case checks a hart that takes completions out of order.
// Run: make sim source/caches/nonblocking_data/component.toml BENCH=nonblocking_data_tb
module nonblocking_data_tb;
    import riscv_pkg::*;
    import core_memory_pkg::*;
    import dcache_uarch_pkg::*;
    import memory_bus_pkg::*;

    localparam longint INSTALLED_BYTES = longint'(`PRISM_RAM_BYTES);
    localparam longint SET_STRIDE_BYTES = longint'(NUM_SETS) * DLINE_BYTES;
    localparam longint SCAN_NS = 10 * longint'(NUM_SETS); // One 10 ns edge per clean set.
    wire [1:0] geometry_done;

    `define PRISM_GEOMETRY_CACHE nonblocking_data
    `include "dcache_tb_geometry.svh"
    `undef PRISM_GEOMETRY_CACHE

    if (1) begin : defer
        `include "nonblocking_data_tb_defer.svh"
    end

    initial begin
        wait (&geometry_done && defer.done);
        $display("PASS nonblocking_data_tb");
        $finish;
    end
endmodule
