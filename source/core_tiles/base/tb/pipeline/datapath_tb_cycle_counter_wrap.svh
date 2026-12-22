// The datapath sets MCYCLE and MCYCLEH bits with a zero operand while the low half wraps.
// Each trial starts the count one cycle closer to the wrap. Checks that the 64-bit
// count carries once, whichever cycle of the instruction the wrap falls in.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;

            logic clk = 1'b0;
            logic n_rst = 1'b0;
            logic high; // The instruction under test writes MCYCLEH.
            logic [11:0] distance; // cycles from the MCYCLE write to the wrap
            logic [31:0] count_high;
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
                        fetch.read_data = {-distance, 20'h00193}; // addi x3,x0,-distance
                    end

                    32'd4: begin
                        fetch.read_data = 32'hb8001073; // csrrw x0,mcycleh,x0
                    end

                    32'd8: begin
                        fetch.read_data = 32'hb0019073; // csrrw x0,mcycle,x3
                    end

                    32'd12: begin
                        fetch.read_data = high ? 32'hb8022073 : 32'hb0022073; // csrrs x0,mcycleh or mcycle,x4
                    end

                    32'd256: begin
                        fetch.read_data = 32'hb8002573; // csrrs x10,mcycleh,x0
                    end

                    32'd260: begin
                        fetch.read_data = 32'hb00025f3; // csrrs x11,mcycle,x0
                    end

                    default: begin
                        fetch.read_data = 32'h00000013; // addi x0,x0,0
                    end
                endcase
            end

            initial begin
                for (int trial = 2; trial < 64; trial++) begin
                    n_rst = 1'b0;
                    high = trial[0];
                    distance = 12'(trial >> 1);
                    repeat (2) begin
                        @(negedge clk);
                    end
                    n_rst = 1'b1;
                    do begin
                        @(negedge clk);
                        #1;
                        if (DUT.retired.valid && DUT.retired.pc == 32'd256) begin
                            count_high = DUT.retired.rd_value;
                        end
                    end while (!(DUT.retired.valid && DUT.retired.pc == 32'd260));
                    assert (count_high == 32'd1 && DUT.retired.rd_value < 32'd256)
                    else begin
                        $fatal(1, "Set of %s %0d cycles before the wrap: count %h_%h", high ? "mcycleh" : "mcycle",
                            distance, count_high, DUT.retired.rd_value);
                    end
                end
                done = 1'b1;
            end
