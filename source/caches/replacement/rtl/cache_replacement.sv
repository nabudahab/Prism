`include "cache_replacement_pkg.vh"

// Combinational victim lookup for one demand port and an optional queue port.
// Each port prefers the lowest invalid way. Capture the result with the miss.
// On rising clk edges, TOUCH records a resident access, INSERT a successful
// installation and INVALIDATE a lost line. INVALIDATE_ALL clears validity
// across the cache and ignores update_set and update_way. The cache supplies
// validity on every lookup. Asynchronous active-low n_rst resets history.
// LEVELS is a mask of level sizes, or zero for a binary tree.
module cache_replacement #(
    parameter int INDEX_W = 1,
    parameter int WAYS = 2,
    parameter int PORTS = 1,
    parameter cache_replacement_pkg::policy_t POLICY = cache_replacement_pkg::TREE_PLRU,
    parameter int LEVELS = 0,
    parameter int SEED = 1,
    localparam int WAY_W = WAYS > 1 ? $clog2(WAYS) : 1
) (
    input logic clk,
    input logic n_rst,
    input logic [PORTS-1:0][INDEX_W-1:0] lookup_set,
    input logic [PORTS-1:0][WAYS-1:0] valid_ways,
    output logic [PORTS-1:0][WAY_W-1:0] victim_way,
    input cache_replacement_pkg::update_t update_kind,
    input logic [INDEX_W-1:0] update_set,
    input logic [WAY_W-1:0] update_way
);
    import cache_replacement_pkg::*;
    localparam int SETS = 1 << INDEX_W;
    typedef logic [WAY_W-1:0] way_t;
    way_t [PORTS-1:0] candidate;

    if (POLICY == CUSTOM) begin : custom
        `include "custom_replacement.svh"
    end
    else if (WAYS == 1) begin : direct_mapped
        assign candidate = '0;
    end
    else if (POLICY == RANDOM) begin : random_policy
        `include "random_replacement.svh"
    end
    else begin : ordered
        // Exact LRU and FIFO order all ways at the root. FIFO moves a way
        // only on installation, including when a snoop leaves a hole.
        localparam int BINARY = 2 * WAYS - 2; // Bits 1 through log2(WAYS).
        localparam int TREE = LEVELS == 0 ? BINARY : LEVELS;
        localparam int MASK = POLICY == TREE_PLRU ? TREE : WAYS;
        wire advance = update_kind == INSERT || (POLICY != FIFO && update_kind == TOUCH);
        `include "tree_plru.svh"
    end

    always_comb begin : allocate
        victim_way = candidate;
        for (int port = 0; port < PORTS; port++) begin
            for (int way = WAYS - 1; way >= 0; way--) begin
                if (!valid_ways[port][way]) begin
                    victim_way[port] = way_t'(way);
                end
            end
        end
    end
endmodule
