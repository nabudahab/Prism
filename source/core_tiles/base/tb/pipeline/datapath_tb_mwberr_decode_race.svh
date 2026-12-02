// Inject a lost dirty line while the datapath decodes CSRRCI, then a second one
// that changes writeback_failed_line on the next edge. Read back MWBERR to check
// that the coincident clear preserves the first deferred line with OVERFLOW.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;

            logic clk = 1'b0;
            logic n_rst = 1'b0;
            logic inject_error = 1'b0;
            int injections = 0;
            logic [31:0] lost_line = 32'h80000100; // writeback_failed_line
            logic saw_clear = 1'b0;
            icache_if fetch();
            dcache_if data();

            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end

            datapath DUT(clk, n_rst, fetch, data, 1'b0, 1'b0, 1'b0);
            assign fetch.hit = n_rst && fetch.read_enable;
            assign fetch.access_fault = 1'b0;
            assign fetch.invalidate_done = fetch.invalidate;
            assign data.hit = 1'b0;
            assign data.access_fault = 1'b0;
            assign data.writeback_failed = inject_error;
            assign data.writeback_failed_line = lost_line;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = '0;
            assign data.clean_done = data.clean;
            assign data.flushed = data.halt;

            always_comb begin
                case (fetch.address)
                    32'd0: begin
                        fetch.read_data = 32'h7c01f3f3; // csrrci x7,mwberr,3
                    end

                    32'd20: begin
                        fetch.read_data = 32'h7c002473; // csrrs x8,mwberr,x0
                    end

                    default: begin
                        fetch.read_data = 32'h00000013; // addi x0,x0,0
                    end
                endcase
            end

            always @(negedge clk) begin
                if (n_rst) begin
                    // The second loss follows on the next edge, inside the
                    // CSRRCI's hold, and replaces the live line.
                    inject_error = injections == 1 ||
                        (injections == 0 && DUT.ifid_r.valid && DUT.ifid_r.instruction.pc == 0);
                    if (inject_error) begin
                        lost_line = injections == 0 ? 32'h80000100 : 32'h80000200;
                        injections++;
                    end
                    #1;
                    if (DUT.retired.valid && !DUT.retired.trap && DUT.retired.pc == 0) begin
                        assert (DUT.retired.rd_value == 0)
                        else begin
                            $fatal(1, "MWBERR loss must arrive on the clear's decode edge");
                        end
                        saw_clear = 1'b1;
                    end
                    if (DUT.retired.valid && !DUT.retired.trap && DUT.retired.pc == 20) begin
                        // First lost line, OVERFLOW and VALID.
                        assert (injections == 2 && saw_clear && DUT.retired.rd_value == 32'h80000103)
                        else begin
                            $fatal(1, "MWBERR clear erased an unseen decode-edge loss: %h", DUT.retired.rd_value);
                        end
                        $display("CASE: MWBERR decode-edge loss survives read-and-clear");
                        done = 1'b1;
                    end
                end
            end

            initial begin
                repeat (2) begin
                    @(negedge clk);
                end
                #1;
                n_rst = 1'b1;
                #1000;
                if (!done) begin
                    $fatal(1, "MWBERR decode race timeout");
                end
            end
