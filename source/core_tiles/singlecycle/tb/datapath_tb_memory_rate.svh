// The datapath runs a dependent LW, ADDI, SW and JAL loop with immediate cache responses.
// Check values and execution rate.
// Run: make sim verification/configs/singlecycle.toml BENCH=datapath_tb CASE=directed

            bit done = 0;
            logic clk=0;
            logic n_rst=0;
            logic halted;
            logic invalidate;

            // Stop this fixture after its checks while the other cases complete.
            always #5 begin
                if (!done) begin
                    clk = ~clk;
                end
            end
            icache_if fetch();
            dcache_if data();
            datapath_report_if report();
            logic [31:0] code[0:7];
            logic [31:0] value=10;
            datapath DUT(.clk(clk),.n_rst(n_rst),.fetch(fetch),.data(data),.report(report),
                .halted(halted),.invalidate_instruction(invalidate),.soft_irq(1'b0),.timer_irq(1'b0),.external_irq(1'b0));
            assign fetch.hit=fetch.read_enable;
            assign fetch.access_fault=0;
            assign fetch.invalidate_done=fetch.invalidate;
            assign fetch.read_data=code[fetch.address[4:2]];
            assign data.hit=data.read_enable || data.write_enable;
            assign data.read_data=value;
            assign data.access_fault=0;
            assign data.flushed=1;
            assign data.clean_done=data.clean;
            assign data.writeback_failed=0;
            assign data.writeback_failed_line=0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;

            always @(posedge clk) begin
                if(n_rst && data.write_enable) begin
                    value<=data.write_data;
                end
            end

            int count=0;
            int cycles=0;
            int last=1; // the first clk edge after reset only starts the fetch
            int loop_count;
            int expected_gap;

            always @(negedge clk) begin
                #1;
                if(n_rst) begin
                    cycles++;
                    if(report.retired[0].valid && !report.retired[0].trap) begin
                        expected_gap = (count > 0 && ((count-1)%4 == 0 || (count-1)%4 == 2)) ? 2 : 1;
                        if(count >= 0 && cycles!=last+expected_gap) begin
                            $fatal(1,"Ready instruction gap=%0d, expected %0d",cycles-last,expected_gap);
                        end

                        loop_count=count-1;
                        if(count==0) begin
                            if(report.retired[0].rd_value!=32'h80000000) begin
                                $fatal(1,"Wrong RAM base");
                            end
                        end
                        else begin
                            if(report.retired[0].pc!=32'(4+(loop_count%4)*4)) begin
                                $fatal(1,"Wrong instruction sequence");
                            end

                            if(loop_count%4 < 2 && (!report.retired[0].rd_write || report.retired[0].rd_value!=32'(10+loop_count/4+loop_count%4))) begin
                                $fatal(1,"Load/ALU dependency failed at instruction %0d",count);
                            end

                            if(loop_count%4==2 && report.retired[0].write_value!=32'(11+loop_count/4)) begin
                                $fatal(1,"Store dependency failed");
                            end
                        end

                        count++;
                        last=cycles;
                        if(count==64) begin
                            $display("CASE dependent LW/ADDI/SW/JAL with one-edge data preparation (%s)","bare datapath");
                            done = 1'b1;
                        end
                    end
                end
            end

            // Each loop loads the prior iteration's store before incrementing it.
            initial begin
                for (int i=0;i<8;i++) begin
                    code[i]=32'h00000013; // addi x0,x0,0
                end
                code[0]=32'h80000137; // lui x2,0x80000
                code[1]=32'h00012083; // lw x1,0(x2)
                code[2]=32'h00108093; // addi x1,x1,1
                code[3]=32'h00112023; // sw x1,0(x2)
                code[4]=32'hff5ff06f; // jal x0,-12
                repeat (3) begin
                    @(negedge clk);
                end
                #2;
                n_rst=1;
            end

            initial begin
                #10000;
                if (!done) begin
                    $fatal(1,"Timed out");
                end
            end
