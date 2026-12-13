        // A simulator can treat the elaboration diagnostic as a warning.
        localparam string MESSAGE = "Implement CUSTOM in source/caches/replacement/rtl/custom_replacement.svh";
        $error("%s", MESSAGE);
`ifndef SYNTHESIS
        initial begin
            $fatal(1, "%s", MESSAGE);
        end
`endif

        // TODO: Choose the width, reset state and transitions of one set.
        localparam int STATE_W = 1;
        logic [STATE_W-1:0] history[SETS];
        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                history <= '{default: '0};
            end
            else begin
                case (update_kind)
                    TOUCH: begin
                        // TODO: Handle a resident access to update_way in update_set.
                    end

                    INSERT: begin
                        // TODO: Handle a successful refill into update_way.
                    end

                    INVALIDATE: begin
                        // TODO: Handle a dropped line, including a snoop invalidation.
                    end

                    INVALIDATE_ALL: begin
                        // TODO: Handle instruction cache invalidation.
                    end

                    default: begin
                    end
                endcase
            end
        end

        // TODO: Choose a way from history[lookup_set[port]] for each port.
        // The enclosing allocator gives invalid ways priority.
        for (genvar port = 0; port < PORTS; port++) begin : lookups
            assign candidate[port] = '0;
        end
