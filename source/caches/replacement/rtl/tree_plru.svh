        // Each level eliminates all but its oldest child in every group.
        // The surviving leaf passes the tests at every level on its path.
        logic [WAY_W-1:0] eligible[PORTS][WAYS];
        for (genvar port = 0; port < PORTS; port++) begin : ports
            always_comb begin
                candidate[port] = '0;
                for (int way = 0; way < WAYS; way++) begin
                    if (&eligible[port][way]) begin
                        candidate[port] = way_t'(way);
                    end
                end
            end
        end

        for (genvar level = 0; level < WAY_W; level++) begin : levels
            localparam int CHILDREN = 2 << level;
            if ((MASK & CHILDREN) == 0) begin : bypass
                for (genvar port = 0; port < PORTS; port++) begin : ports
                    for (genvar way = 0; way < WAYS; way++) begin : leaves
                        assign eligible[port][way][level] = 1'b1;
                    end
                end
            end
            else begin : split
                localparam int GROUPS = parents(MASK, CHILDREN);
                localparam int FANOUT = CHILDREN / GROUPS;
                localparam int SPAN = WAYS / CHILDREN;
                for (genvar group = 0; group < GROUPS; group++) begin : nodes
                    localparam int BASE = group * FANOUT;
                    logic [FANOUT-1:0] newer[PORTS][FANOUT];
                    for (genvar lo = 0; lo < FANOUT; lo++) begin : children
                        // One bit per unordered pair. Reset orders siblings
                        // by index. A touch changes only pairs containing it.
                        for (genvar hi = lo + 1; hi < FANOUT; hi++) begin : pairs
                            logic [SETS-1:0] lo_newer;
                            wire touch_lo = int'(update_way) / SPAN == BASE + lo;
                            wire touch_hi = int'(update_way) / SPAN == BASE + hi;
                            always_ff @(posedge clk or negedge n_rst) begin
                                if (!n_rst) begin
                                    lo_newer <= '0;
                                end
                                else if (advance && (touch_lo || touch_hi)) begin
                                    lo_newer[update_set] <= touch_lo;
                                end
                            end
                            for (genvar port = 0; port < PORTS; port++) begin : compare_pair
                                assign newer[port][lo][hi] = lo_newer[lookup_set[port]];
                                assign newer[port][hi][lo] = !lo_newer[lookup_set[port]];
                            end
                        end
                        for (genvar port = 0; port < PORTS; port++) begin : select_child
                            localparam int FIRST = (BASE + lo) * SPAN;
                            assign newer[port][lo][lo] = 1'b0;
                            for (genvar leaf = FIRST; leaf < FIRST + SPAN; leaf++) begin : leaves
                                assign eligible[port][leaf][level] = ~|newer[port][lo];
                            end
                        end
                    end
                end
            end
        end
