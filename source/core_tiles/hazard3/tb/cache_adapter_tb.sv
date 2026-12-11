`include "coherent_bus_if.vh"
`timescale 1ns/1ps
`include "ahb5_pkg.vh"
`include "cache_fabric_if.vh"
`include "memory_map_pkg.vh"
`include "soc_config_pkg.vh"

// Independent cache_adapter instances receive AHB stimulus and modeled fabric
// responses. Internal handshakes are observed without forces.
// contract: uncached transports check phases, lanes, faults, reservations, fetch
// word selection for word and halfword fetches, reset, and halt deferred behind
// an outstanding data read.
// maintenance: idle AHB channels check fence_rdy with and without a request,
// each fence's clean, invalidation and completion order, back-to-back fences,
// and FENCE.I invalidation that finishes after halt rises.
// snoop: bus snoops through the uncached transport clear the LR reservation of
// their line, including while the SC waits for its bus lock.
// lock: exclusives run under the bus lock of their line, an SC within the hold
// shares its LR's lock, and expiry, FENCE or an ordinary load end the hold.
// Case files beside this bench use cache_adapter_tb_<case>.svh.
// Run: make sim source/core_tiles/hazard3/core.toml BENCH=cache_adapter_tb
module cache_adapter_tb;
    import ahb5_pkg::*;

    if (1) begin : contract
        `include "cache_adapter_tb_contract.svh"
    end

    if (1) begin : maintenance
        `include "cache_adapter_tb_maintenance.svh"
    end

    if (1) begin : snoop
        `include "cache_adapter_tb_snoop.svh"
    end

    if (1) begin : lock
        `include "cache_adapter_tb_lock.svh"
    end

    initial begin
        wait (contract.done && maintenance.done && snoop.done && lock.done);
        $display("PASS: Hazard3 cache adapter contract, maintenance, snoops and line locks");
        $finish;
    end
endmodule
