`ifndef CACHE_REPLACEMENT_PKG_VH
`define CACHE_REPLACEMENT_PKG_VH
package cache_replacement_pkg;
    localparam int MAX_WAYS = 8;
    typedef enum logic [2:0] {TREE_PLRU, LRU, FIFO, RANDOM, CUSTOM} policy_t;
    typedef enum logic [2:0] {IDLE, TOUCH, INSERT, INVALIDATE, INVALIDATE_ALL} update_t;

    // Each power of two in the mask names a level's total child count.
    // The root has one node. The nearest smaller level supplies the parents.
    function automatic int parents(input int mask, input int children);
        int count;
        count = 1;
        for (int level = 2; level < children; level *= 2) begin
            if ((mask & level) != 0) begin
                count = level;
            end
        end
        return count;
    endfunction
endpackage
`endif
