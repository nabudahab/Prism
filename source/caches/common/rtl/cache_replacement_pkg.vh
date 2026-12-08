`ifndef CACHE_REPLACEMENT_PKG_VH
`define CACHE_REPLACEMENT_PKG_VH

// Tree pseudo-LRU replacement for caches of up to MAX_WAYS ways, a power of
// two. A set keeps WAYS-1 node bits in heap order: node 0 is the root and
// node n has children 2n+1 (lower half) and 2n+2 (upper half). A node bit of
// 1 sends the victim search to the upper half. With two ways the single bit
// names the way that was not accessed last, which is exact LRU.
// Pass the cache's WAYS as a constant; unused high node bits pass through.
// Call the functions from continuous assignments: Verilator 5.020 discards
// plru_touch's result inside a clocked block of a generate loop.
package cache_replacement_pkg;
    localparam int MAX_WAYS = 8;
    localparam int MAX_LEVELS = 3; // log2(MAX_WAYS)
    typedef logic [MAX_WAYS-2:0] plru_t;
    typedef logic [MAX_LEVELS-1:0] plru_way_t;

    function automatic int levels(input int ways);
        int count;
        count = 0;
        for (int level = 0; level < MAX_LEVELS; level++) begin
            if ((1 << level) < ways) begin
                count++;
            end
        end
        return count;
    endfunction

    // Way to replace next: follow the node bits from the root.
    function automatic plru_way_t plru_victim(input plru_t nodes, input int ways);
        int node;
        plru_way_t way;
        node = 0;
        way = '0;
        for (int level = 0; level < MAX_LEVELS; level++) begin
            if (level < levels(ways)) begin
                way = {way[MAX_LEVELS-2:0], nodes[node]};
                node = 2 * node + 1 + int'(nodes[node]);
            end
        end
        return way;
    endfunction

    // Node bits after an access to way: each node on its path points away from it.
    function automatic plru_t plru_touch(input plru_t nodes, input plru_way_t way, input int ways);
        plru_t touched;
        int node;
        logic upper;
        touched = nodes;
        node = 0;
        for (int level = 0; level < MAX_LEVELS; level++) begin
            if (level < levels(ways)) begin
                upper = way[levels(ways) - 1 - level];
                touched[node] = !upper;
                node = 2 * node + 1 + int'(upper);
            end
        end
        return touched;
    endfunction
endpackage
`endif
