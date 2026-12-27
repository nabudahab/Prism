// Clear MINSTRET and execute successive INSTRET reads. Check that each result includes
// all older retirements.
// Run: make sim verification/configs/singlecycle.toml BENCH=datapath_tb CASE=directed

            bit done = 0;
            logic clk = 0;
            logic n_rst = 0;
            logic halted;
            logic invalidate;
            logic retiring;
            logic saw_first = 0;
            logic [31:0] first_value;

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
            assign fetch.hit = fetch.read_enable;
            assign fetch.access_fault = 0;
            assign fetch.invalidate_done = fetch.invalidate;
            assign data.hit = 0;
            assign data.read_data = 0;
            assign data.access_fault = 0;
            assign data.flushed = 1;
            assign data.clean_done = data.clean;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign retiring = n_rst && report.retired[0].valid && !report.retired[0].trap;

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

                    default: begin
                        fetch.read_data = 32'h10500073; // wfi
                    end
                endcase
            end

            // The clear takes effect after its own retirement, so the reads see 4 and 5.
            always @(negedge clk) begin
                #1;
                if (retiring && report.retired[0].pc == 32'd20) begin
                    saw_first = 1;
                    first_value = report.retired[0].rd_value;
                end

                if (retiring && report.retired[0].pc == 32'd24) begin
                    if (!saw_first || first_value != 32'd4 || report.retired[0].rd_value != 32'd5) begin
                        $fatal(1, "INSTRET reads first=%0d second=%0d, expected 4 and 5", first_value, report.retired[0].rd_value);
                    end

                    $display("CASE consecutive INSTRET reads include older retirements");
                    done = 1;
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
