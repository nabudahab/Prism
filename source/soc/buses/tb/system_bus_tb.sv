`timescale 1ns/1ps
`include "memory_port_if.vh"
`include "mmio_if.vh"
`include "memory_map_pkg.vh"

// Router with registered targets, an independently clocked immediate/stalling
// MMIO target model, and independently clocked RAM/ROM models that complete on
// the capture edge or after a set delay, all at 100 MHz. Operation scoreboards
// survive router reset.
// Checks capture-parallel routing, two-edge RAM reads/errors, RAM read errors
// returned to their requester, RAM port addresses relative to RAM_BASE, target
// isolation, adjacent target changes, requester isolation, consuming reads,
// error capture, exactly-once MMIO completion before/after router reset, and
// same-edge RAM/ROM completion passed upstream on that edge with one access.
// Stubs bound this bench to routing; the storage and decoder benches check targets.
// Case files beside this bench use system_bus_tb_<case>.svh.
// Cases: registered, immediate_mmio, immediate_storage.
// Run: make sim source/soc/buses/blocking.toml BENCH=system_bus_tb
module system_bus_tb;
    import memory_bus_pkg::*;
    import memory_map_pkg::*;
    bit registered_done = 0;
    bit immediate_done = 0;
    bit storage_done = 0;
    `include "system_bus_tb_registered.svh"

    if (1) begin : immediate_mmio
        `include "system_bus_tb_immediate_mmio.svh"
    end

    if (1) begin : immediate_storage
        `include "system_bus_tb_immediate_storage.svh"
    end

    initial begin
        wait (registered_done && immediate_done && storage_done);
        $display("PASS system_bus_tb");
        $finish;
    end

    initial begin
        #100000; // 100 us bounds every 100-MHz fixture case.
        $fatal(1, "system_bus_tb timeout");
    end
endmodule
