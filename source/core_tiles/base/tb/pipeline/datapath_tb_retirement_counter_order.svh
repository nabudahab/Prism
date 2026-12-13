// The datapath executes consecutive INSTRET reads. Check that the register values include
// all older retired instructions. With event counters, JALR redirects under
// every predictor policy. The skipped branch must not count as a transfer.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;

            logic clk = 1'b0;
            logic n_rst = 1'b0;
            logic saw_first = 1'b0;
            logic [31:0] first_value;
            icache_if fetch();
            dcache_if data();

            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end

            datapath DUT (
                .clk(clk),
                .n_rst(n_rst),
                .icache(fetch),
                .dcache(data),
                .soft_irq(1'b0),
                .timer_irq(1'b0),
                .external_irq(1'b0)
            );

            assign fetch.hit = n_rst && fetch.read_enable;
            assign fetch.access_fault = 1'b0;
            assign fetch.invalidate_done = fetch.invalidate;
            assign data.hit = 1'b0;
            assign data.access_fault = 1'b0;
            assign data.writeback_failed = 1'b0;
            assign data.writeback_failed_line = '0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = '0;
            assign data.clean_done = data.clean;
            assign data.flushed = data.halt;

            always_comb begin
                case (fetch.address)
                    32'd0: begin
                        fetch.read_data = 32'hb0205073; // csrrwi x0,minstret,0
                    end

                    32'd4: begin
                        fetch.read_data = 32'h00100093; // addi x1,x0,1
                    end

                    32'd8: begin
                        fetch.read_data = 32'h00200113; // addi x2,x0,2
                    end

                    32'd12: begin
                        fetch.read_data = 32'h00300193; // addi x3,x0,3
                    end

                    32'd16: begin
                        fetch.read_data = 32'h00400213; // addi x4,x0,4
                    end

                    32'd20: begin
                        fetch.read_data = 32'hc0202573; // csrrs x10,instret,x0
                    end

                    32'd24: begin
                        fetch.read_data = 32'hc02025f3; // csrrs x11,instret,x0
                    end

                    32'd28: begin
                        fetch.read_data = 32'h02400067; // jalr x0,36(x0)
                    end

                    32'd32: begin
                        fetch.read_data = 32'h00000063; // beq x0,x0,0
                    end

                    32'd36: begin
                        fetch.read_data = 32'hfc002573; // csrrs x10,0xfc0,x0
                    end

                    32'd40: begin
                        fetch.read_data = 32'hfc1025f3; // csrrs x11,0xfc1,x0
                    end

                    default: begin
                        fetch.read_data = 32'h10500073; // wfi
                    end
                endcase
            end

            always @(negedge clk) begin
                #1;
                if (n_rst && DUT.retired.valid && !DUT.retired.trap) begin
                    if (DUT.retired.pc == 32'd20) begin
                        saw_first = 1'b1;
                        first_value = DUT.retired.rd_value;
                    end
                    if (DUT.retired.pc == 32'd24) begin
                        $display("COUNTER_ORDER first=%0d expected=4 second=%0d expected=5", first_value, DUT.retired.rd_value);
                        assert (saw_first && first_value == 32'd4 && DUT.retired.rd_value == 32'd5)
                        else begin
                            $fatal(1, "INSTRET reads miss preceding retirements");
                        end
                        done = !EVENT_COUNTERS;
                    end
                    if (DUT.retired.pc == 32'd36 || DUT.retired.pc == 32'd40) begin
                        assert (DUT.retired.rd_value == 1)
                        else begin
                            $fatal(1, "Event read at %h expected 1, got %h", DUT.retired.pc, DUT.retired.rd_value);
                        end
                        done = DUT.retired.pc == 32'd40;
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
                    $fatal(1, "Counter ordering timeout");
                end
            end
