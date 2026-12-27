// The datapath executes FENCE, FENCE.I and WFI against bench cache models that
// acknowledge clean and invalidate MAINTENANCE_DELAY edges after the request.
// Check that the hart holds each request until its acknowledgment, that
// FENCE.I retires only after a completed data clean and a completed
// instruction invalidation, that invalidate_instruction marks only FENCE.I
// retirement, and that FENCE retires without a trap.
// Run: make sim verification/configs/singlecycle.toml BENCH=datapath_tb CASE=directed

            localparam int MAINTENANCE_DELAY = 3; // edges from request to acknowledgment
            bit done = 0;
            logic clk = 0;
            logic n_rst = 0;
            logic halted;
            logic invalidate;
            logic retiring;
            int clean_edges = 0; // edges with clean held and not yet acknowledged
            int invalidate_edges = 0;
            int cleans = 0; // completed clean handshakes
            int invalidations = 0; // completed invalidate handshakes
            int cleans_at_retire = 0; // cleans at the previous retirement
            int invalidations_at_retire = 0;
            bit fence_retired = 0;
            logic invalidate_at_edge; // invalidate_instruction before the last rising edge

            // Stop this fixture after its checks while the other cases complete.
            always #5 begin
                if (!done) begin
                    clk = ~clk;
                end
            end
            icache_if fetch();
            dcache_if data();
            datapath_report_if report();
            datapath DUT(.clk(clk),.n_rst(n_rst),.fetch(fetch),.data(data),.report(report),
                .halted(halted),.invalidate_instruction(invalidate),.soft_irq(1'b0),.timer_irq(1'b0),.external_irq(1'b0));
            // Invalidation suppresses lookups, as icache_if.vh requires.
            assign fetch.hit = fetch.read_enable && !fetch.invalidate;
            assign fetch.access_fault = 0;
            assign fetch.invalidate_done = fetch.invalidate && invalidate_edges >= MAINTENANCE_DELAY;
            assign data.hit = 0;
            assign data.read_data = 0;
            assign data.access_fault = 0;
            assign data.flushed = 1;
            assign data.clean_done = data.clean && clean_edges >= MAINTENANCE_DELAY;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign retiring = n_rst && report.retired[0].valid && !report.retired[0].trap;

            always_comb begin
                case (fetch.address)
                    32'd0: begin
                        fetch.read_data = 32'h0ff0000f; // fence iorw,iorw
                    end

                    32'd4: begin
                        fetch.read_data = 32'h0000100f; // fence.i
                    end

                    default: begin
                        fetch.read_data = 32'h10500073; // wfi
                    end
                endcase
            end

            // A request held through an edge without its acknowledgment advances
            // the model's count; release returns it to zero. report publishes a
            // retirement on the rising edge that ends it, so the retiring
            // cycle's invalidate_instruction is sampled here.
            always @(posedge clk) begin
                invalidate_at_edge = invalidate;
                if (n_rst) begin
                    if (data.clean && data.clean_done) begin
                        cleans++;
                    end
                    if (fetch.invalidate && fetch.invalidate_done) begin
                        invalidations++;
                    end
                    clean_edges <= data.clean && !data.clean_done ? clean_edges + 1 : 0;
                    invalidate_edges <= fetch.invalidate && !fetch.invalidate_done ? invalidate_edges + 1 : 0;
                end
            end

            // Requests stay high until acknowledged (dcache_if.vh, icache_if.vh).
            always @(negedge clk) begin
                if (n_rst && clean_edges > 0 && !data.clean) begin
                    $fatal(1, "FENCE: clean released before clean_done");
                end
                if (n_rst && invalidate_edges > 0 && !fetch.invalidate) begin
                    $fatal(1, "FENCE.I: invalidate released before invalidate_done");
                end
            end

            always @(negedge clk) begin
                #1;
                if (retiring) begin
                    if (report.retired[0].pc == 32'd0) begin
                        if (invalidate_at_edge) begin
                            $fatal(1, "FENCE retirement raised invalidate_instruction");
                        end
                        fence_retired = 1;
                    end

                    if (report.retired[0].pc == 32'd4) begin
                        if (cleans == cleans_at_retire || invalidations == invalidations_at_retire) begin
                            $fatal(1, "FENCE.I retired after %0d data cleans and %0d instruction invalidations",
                                cleans - cleans_at_retire, invalidations - invalidations_at_retire);
                        end
                        if (!invalidate_at_edge) begin
                            $fatal(1, "FENCE.I retirement without invalidate_instruction");
                        end
                        if (!fence_retired) begin
                            $fatal(1, "FENCE did not retire before FENCE.I");
                        end
                        $display("CASE FENCE.I retires after a completed clean and invalidation");
                        done = 1;
                    end
                    cleans_at_retire = cleans;
                    invalidations_at_retire = invalidations;
                end
            end

            initial begin
                repeat (2) begin
                    @(negedge clk);
                end
                #1;
                n_rst = 1;
            end

            initial begin
                #10000;
                if (!done) begin
                    $fatal(1, "Timed out");
                end
            end
