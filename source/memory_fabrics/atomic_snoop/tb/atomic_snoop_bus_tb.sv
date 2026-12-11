`timescale 1ns/1ps
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "memory_port_if.vh"
`include "mmio_if.vh"
`include "atomic_snoop_uarch_pkg.vh"
`include "memory_map_pkg.vh"

// Evaluate diagnostics only on failure; expanding a string-valued task at every
// clocked check duplicates its temporaries across the independent environments.
`define BUS_CHECK(CONDITION, MESSAGE) \
    if (!(CONDITION)) begin \
        report_failure(environment_index, trial, $time, NUM_TILES, CLEAN_LINE_SOURCE, \
            int'(expected_state), int'(environments[environment_index].dut.state), MESSAGE); \
    end

// Independent atomic snooping buses use scripted requester/peer stubs and byte-write RAM.
// Within each six-environment group: 0/1 use one tile, 2/3 two, 4/5 three.
// Even slots use memory supply; odd slots use peer supply.
// Groups starting at 0/6/12/18 use bypass/request/response/both stages, respectively.
// Slots 24..47 cover one/two masters, one/two/three tiles and all four stage
// combinations. Master addresses choose snooped or uncached beats; dirty peers
// drain before the masked access, and a rejected low or high drain beat
// completes the master's beat with error before it reaches memory. Two-master
// slots also write one beat from both masters together with distinct sparse
// masks and check every lane of the result.
// Each reference FSM checks state, commands, payloads, completion ownership and
// inter-transaction gaps with zero-to-five-cycle RAM waits and selected beat errors.
// Fetch trials perturb the independent data payload while checking the full
// downstream command through every waiting edge.
// Tile-only slots run STRESS_TRANSACTIONS (default 300) mixed random transactions;
// master slots run one fifth as many. Every slot resets a stalled beat.
// Nonallocating tile beats use COHERENT_NONE; cacheable addresses snoop peers
// and drain a dirty line before the masked beat, including rejected drains.
// Diagnostic trials: bit 0 selects tile/master owner, bit 1 duplicate DIRTY/
// clean+DIRTY peers, bit 2 memory/peer supply. Each checks the assertion predicate
// between clock edges, then resets before the fatal assertion samples the fault.
// Lock trials: bit 0 memory/peer supply, bit 1 request stage, bit 2 response
// stage. Each takes line locks and checks that the first read after a grant
// waits for every peer answer and returns the supplier's line, and that a peer can
// write back its dirty line while the other tile holds a lock on it.
// Paced-beat trials: an owner holds both enables low between the beats of its
// write-back; bit 0 request stage, bit 1 response stage.
// Lock handoff trials: a waiter on a line that another tile keeps
// relocking is served within a bound, with mutual exclusion on every edge.
// +trace prints sampled beats.
// Stubs bound these checks to bus protocol/routing; dcache_tb checks cache behavior.
// Case files beside this bench use atomic_snoop_bus_tb_<case>.svh.
// Cases: holder_diagnostics, environments, lock, lock_handoff, paced_beats.
// Run: make sim source/memory_fabrics/atomic_snoop/fabric.toml BENCH=atomic_snoop_bus_tb
// Run: make sim configs/duo.toml BENCH=atomic_snoop_bus_tb.sv
module atomic_snoop_bus_tb #(
    parameter int STRESS_TRANSACTIONS = 300
);
    task automatic report_failure(input int environment_number,
        input string trial_name,
        input time moment,
        input int tiles,
        input bit clean_source,
        input int reference_state,
        input int observed_state,
        input string message);
        /* verilator no_inline_task */
        $fatal(1, "environment=%0d trial=%s time=%0t tiles=%0d source=%0d ref=%0d dut=%0d: %s",
            environment_number, trial_name, moment, tiles, clean_source, reference_state, observed_state, message);
    endtask

    localparam int ENVIRONMENTS = 48;
    wire [ENVIRONMENTS-1:0] environments_done;
    wire [7:0] diagnostic_done;
    wire [7:0] lock_done;
    wire [11:0] lock_handoff_done;
    wire [3:0] paced_done;
    for (genvar diagnostic = 0; diagnostic < 8; diagnostic++) begin : holder_diagnostics
        `include "atomic_snoop_bus_tb_holder_diagnostics.svh"
    end
    for (genvar handoff = 0; handoff < 12; handoff++) begin : lock_handoff
        `include "atomic_snoop_bus_tb_lock_handoff.svh"
    end
    for (genvar variant = 0; variant < 8; variant++) begin : lock_trials
        `include "atomic_snoop_bus_tb_lock.svh"
    end
    for (genvar variant = 0; variant < 4; variant++) begin : paced_beats
        `include "atomic_snoop_bus_tb_paced_beats.svh"
    end
    for (genvar environment_index = 0; environment_index < ENVIRONMENTS;
            environment_index++) begin : environments
        `include "atomic_snoop_bus_tb_environments.svh"
    end

    initial begin
        wait (&environments_done && &diagnostic_done && &lock_done && &lock_handoff_done && &paced_done);
        $display("PASS atomic_snoop_bus_tb: all 48 environments, 8 holder diagnostics, 8 lock trials, 12 lock handoffs and 4 paced-beat trials");
        $finish;
    end
endmodule
`undef BUS_CHECK
