`timescale 1ns/1ps
`include "tile_selection.vh"
`include "riscv_pkg.vh"
`include "core_memory_pkg.vh"
`include "dcache_uarch_pkg.vh"
`include "memory_map_pkg.vh"
`include "memory_bus_pkg.vh"
`include "cache_fabric_if.vh"
`include "dcache_if.vh"
`include "dcache_queue_check.vh"
`include "coherent_bus_if.vh"
`include "memory_port_if.vh"
`include "mmio_if.vh"
`include "atomic_snoop_uarch_pkg.vh"

// Independent dcache instances use hart drivers and delayed RAM or MMIO targets.
// The adjacent dcache_tb_<case>.svh files implement accesses, errors, mmio, stores and
// coherence. Each case places its same-set addresses whole set strides apart for the
// selected DIDX_W, and prints SKIP when they leave the cacheable RAM window or, for a
// trial with a store queue, installed RAM. The final PASS line names the cases that
// ran and those that printed SKIP.
// The stores and coherence drivers select one parameter setting at a time.
// ZERO_WAIT selects first-edge responses in accesses and stores. CASE=-1 runs
// all coherence environments. Values 0 through 23 select one alongside the private cases.
// The geometry trials run with the selected manifest.
// The other fixtures use two-way recency and 16-byte lines for directed beat timing.
// +trace prints coherence traffic and +stress_only selects random coherence trials.
// Run: make sim source/caches/probed_data/component.toml BENCH=dcache_tb
module dcache_tb #(
    parameter bit ZERO_WAIT = 1'b0,
    parameter int CASE = -1
);
    import riscv_pkg::*;
    import core_memory_pkg::*;
    import dcache_uarch_pkg::*;
    import memory_bus_pkg::*;

    function automatic bit resident(input dcache_set_t [NUM_SETS-1:0] lines, input word_t address);
        daddr_t line;
        bit found;
        line = daddr_t'(address);
        found = 0;
        for (int way = 0; way < DWAYS; way++) begin
            found |= frame_valid(lines[line.idx].frames[way]) && lines[line.idx].frames[way].tag == line.tag;
        end
        return found;
    endfunction

    // Cases compare their address spans with the window that is_cacheable accepts.
    localparam longint CACHEABLE_BYTES = longint'(memory_map_pkg::RAM_LAST) - longint'(memory_map_pkg::RAM_BASE) + 1;
    // A cache with a store queue completes a store to a line outside installed RAM
    // with access_fault, so its trials keep their spans within INSTALLED_BYTES.
    localparam longint INSTALLED_BYTES = longint'(`PRISM_RAM_BYTES);
    localparam longint SET_STRIDE_BYTES = longint'(NUM_SETS) * (1 << (DBLK_W + DBYT_W));
    // A maintenance scan spends at least one edge on each set, so scan bounds add
    // SCAN_EDGES edges per scan and case timeouts add SCAN_NS per scan.
    localparam int SCAN_EDGES = NUM_SETS;
    localparam longint SCAN_NS = 10 * longint'(NUM_SETS); // 10 ns per edge

    localparam bit DIRECTED = DWAYS == 2 && DLINE_BYTES == 16 &&
        (POLICY == cache_replacement_pkg::TREE_PLRU || POLICY == cache_replacement_pkg::LRU);
    wire [1:0] geometry_done;
    if (1) begin : geometry
        // Trial 0 uses direct stores and trial 1 queues up to four.
        `define PRISM_GEOMETRY_CACHE dcache #(.STORE_QUEUE_SIZE(trial == 0 ? 0 : 4))
        `include "dcache_tb_geometry.svh"
        `undef PRISM_GEOMETRY_CACHE
    end

    localparam int STORE_TRIALS = 5;
    wire [STORE_TRIALS-1:0] stores_done;
    wire [STORE_TRIALS-1:0] stores_skipped;

    wire [2:0] directed_done;
    wire [1:0] directed_skipped;

    if (DIRECTED) begin : accesses
        `include "dcache_tb_accesses.svh"
        assign directed_done[0] = done;
        assign directed_skipped[0] = skipped;
    end

    if (DIRECTED) begin : errors
        `include "dcache_tb_errors.svh"
        assign directed_done[1] = done;
        assign directed_skipped[1] = skipped;
    end

    if (DIRECTED) begin : mmio
        `include "dcache_tb_mmio.svh"
        assign directed_done[2] = done;
    end

    if (DIRECTED) begin : stores
        `include "dcache_tb_stores.svh"
    end
    else begin : no_stores
        assign stores_done = '1;
        assign stores_skipped = '1;
    end

    wire [23:0] coherence_done;
    wire [23:0] coherence_skipped;

    // A cache's depth and protocol select one of four instances per tile.
    function automatic int cache_variant(input int environment, input int tile);
        int protocol;
        protocol = (environment % 12) / 4;
        return (environment < 12 ? 0 : 2) +
            int'(protocol == 1 || (protocol == 2 && tile % 2 == 0));
    endfunction

    if (DIRECTED) begin : coherence
        `include "dcache_tb_coherence.svh"
    end
    else begin : no_coherence
        assign coherence_done = '1;
        assign coherence_skipped = '1;
    end

    // Names the bound a SKIP line compares with.
    function automatic string limit_name(input bit queued);
        if (queued) begin
            return "installed RAM";
        end
        return "the cacheable RAM window";
    endfunction

    // Appends one summary entry to a comma-separated list.
    function automatic string joined(input string list,
        input string entry);
        if (list == "") begin
            return entry;
        end
        return {list, ", ", entry};
    endfunction

    initial begin
        string cases[2]; // [0] cases that ran, [1] cases that printed SKIP
        string depths[2]; // store-depth trials, split the same way
        string environments[2]; // selected coherence environments, split the same way
        wait (&geometry_done);
        if (!DIRECTED) begin
            $display("PASS: dcache_tb geometry");
            $finish;
        end
        wait (directed_done[0] && directed_done[1] && directed_done[2] && (&stores_done) && (&coherence_done));
        cases[directed_skipped[0]] = joined(cases[directed_skipped[0]], "accesses");
        cases[directed_skipped[1]] = joined(cases[directed_skipped[1]], "errors");
        cases[0] = joined(cases[0], "mmio");
        // Store trials name their queue DEPTH: 0, then 1 << (trial - 1).
        for (int trial = 0; trial < STORE_TRIALS; trial++) begin
            depths[stores_skipped[trial]] = {depths[stores_skipped[trial]],
                $sformatf(" %0d", trial == 0 ? 0 : 1 << (trial - 1))};
        end
        for (int environment = 0; environment < 24; environment++) begin
            if (CASE < 0 || CASE == environment) begin
                environments[coherence_skipped[environment]] = {environments[coherence_skipped[environment]],
                    $sformatf(" %0d", environment)};
            end
        end
        for (int group = 0; group < 2; group++) begin
            if (depths[group] != "") begin
                cases[group] = joined(cases[group], {"stores DEPTH", depths[group]});
            end
            if (environments[group] != "") begin
                cases[group] = joined(cases[group], {"coherence environment", environments[group]});
            end
        end
        if (cases[1] == "") begin
            $display("PASS: dcache_tb ran %s", cases[0]);
        end
        else begin
            $display("PASS: dcache_tb ran %s; skipped %s, each with its reason on a SKIP line above",
                cases[0], cases[1]);
        end
        $finish;
    end

    // Each shared driver runs its trials sequentially, with a per-trial timeout and a 10 ns handoff.
    initial begin
        #((CASE < 0 ? 64'd24 : longint'(STORE_TRIALS)) * (10000000 + 100 * SCAN_NS + 10));
        $fatal(1, "D-cache store queue timeout");
    end
endmodule
